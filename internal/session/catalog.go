package session

import (
	"context"
	"errors"
	"fmt"

	"github.com/akonwi/kit/internal/identifier"
)

// Kinds of persisted catalog changes.
const (
	CatalogSessionCreated = "session.created"
	CatalogSessionUpdated = "session.updated"
	CatalogSessionDeleted = "session.deleted"
	CatalogResync         = "session.catalog.changed"
)

// CatalogChange is an invalidation hint, not a snapshot of the changed row.
// ID is empty for CatalogResync, which requires a fresh list.
type CatalogChange struct {
	Kind string
	ID   string
}

const retainedCatalogChanges = 256

// catalogLog and its subscribers' cursors are guarded by Manager.mu.
type catalogLog struct {
	entries [retainedCatalogChanges]CatalogChange
	next    uint64
	changed chan struct{}
}

// CatalogSubscription reads changes made after subscription. It is used by
// one goroutine at a time and has no resources for the caller to release.
type CatalogSubscription struct {
	manager *Manager
	cursor  uint64
}

// SubscribeCatalog subscribes to future persisted session catalog changes.
// Subscribe before reading the initial list so a concurrent write is not lost.
func (m *Manager) SubscribeCatalog() *CatalogSubscription {
	m.mu.Lock()
	defer m.mu.Unlock()
	subscription := &CatalogSubscription{manager: m}
	if !m.closed {
		if m.catalog == nil {
			m.catalog = &catalogLog{changed: make(chan struct{})}
		}
		subscription.cursor = m.catalog.next
	}
	return subscription
}

// Next waits for the next change. On overflow it returns CatalogResync and
// resumes at the live edge. Shutdown wakes readers and returns ErrClosed.
func (s *CatalogSubscription) Next(ctx context.Context) (CatalogChange, error) {
	m := s.manager
	for {
		m.mu.Lock()
		if m.closed {
			m.mu.Unlock()
			return CatalogChange{}, ErrClosed
		}
		if err := ctx.Err(); err != nil {
			m.mu.Unlock()
			return CatalogChange{}, err
		}
		log := m.catalog
		if log.next-s.cursor > retainedCatalogChanges {
			s.cursor = log.next
			m.mu.Unlock()
			return CatalogChange{Kind: CatalogResync}, nil
		}
		if s.cursor < log.next {
			change := log.entries[s.cursor%retainedCatalogChanges]
			s.cursor++
			m.mu.Unlock()
			return change, nil
		}
		changed := log.changed
		m.mu.Unlock()
		select {
		case <-ctx.Done():
			return CatalogChange{}, ctx.Err()
		case <-changed:
		}
	}
}

// publishCatalog queues hints after a persisted write is visible. It never
// waits for subscribers. The caller must not hold m.mu.
func (m *Manager) publishCatalog(changes ...CatalogChange) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.catalog == nil || len(changes) == 0 {
		return
	}
	log := m.catalog
	for _, change := range changes {
		log.entries[log.next%retainedCatalogChanges] = change
		log.next++
	}
	close(log.changed)
	log.changed = make(chan struct{})
}

func (m *Manager) catalogWatching() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return !m.closed && m.catalog != nil
}

// publishCatalogRename refreshes the renamed row and the children whose
// projected parent name changed. If that fan-out is too large or the read
// fails, subscribers can recover with List.
func (m *Manager) publishCatalogRename(ctx context.Context, id string) {
	if !m.catalogWatching() {
		return
	}
	records, err := m.store.ListSessions(ctx, "")
	if err != nil {
		m.publishCatalog(CatalogChange{Kind: CatalogResync})
		return
	}
	changes := []CatalogChange{{Kind: CatalogSessionUpdated, ID: id}}
	for _, record := range records {
		if record.ParentSessionID == id {
			if len(changes) == retainedCatalogChanges {
				m.publishCatalog(CatalogChange{Kind: CatalogResync})
				return
			}
			changes = append(changes, CatalogChange{Kind: CatalogSessionUpdated, ID: record.ID})
		}
	}
	m.publishCatalog(changes...)
}

// CatalogRecord reads a persisted session's current list metadata without
// loading its runtime. Temporary and archived sessions are not in the catalog.
func (m *Manager) CatalogRecord(ctx context.Context, id string) (SessionRecord, error) {
	if err := m.beginOperation(); err != nil {
		return SessionRecord{}, err
	}
	defer m.ops.Done()
	if !identifier.Valid(id, "session_") {
		return SessionRecord{}, fmt.Errorf("%w: invalid session id", ErrInvalidInput)
	}
	record, err := m.store.GetSession(ctx, id)
	if err != nil {
		return SessionRecord{}, err
	}
	if !record.Persistent || record.ArchivedAt != nil {
		return SessionRecord{}, fmt.Errorf("session %q: %w", id, ErrNotFound)
	}
	if err := m.populateCatalogParentName(ctx, &record); err != nil {
		return SessionRecord{}, err
	}
	return record, nil
}

func (m *Manager) populateCatalogParentName(ctx context.Context, record *SessionRecord) error {
	if id := record.ParentSessionID; id != "" {
		parent, err := m.store.GetSession(ctx, id)
		if err == nil {
			record.ParentSessionName = parent.Name
		} else if !errors.Is(err, ErrNotFound) {
			return err
		}
	}
	return nil
}
