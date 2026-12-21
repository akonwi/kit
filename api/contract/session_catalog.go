package contract

import (
	"errors"
	"fmt"

	"github.com/akonwi/kit/internal/identifier"
)

const (
	// SessionCatalogEventCreated carries the projection of a newly listed session.
	SessionCatalogEventCreated = "session.created"
	// SessionCatalogEventUpdated carries the replacement projection of a listed session.
	SessionCatalogEventUpdated = "session.updated"
	// SessionCatalogEventDeleted removes the named session from the catalog.
	SessionCatalogEventDeleted = "session.deleted"
	// SessionCatalogEventChanged tells clients to reload the catalog.
	SessionCatalogEventChanged = "session.catalog.changed"
)

// SessionCatalogEvent is a catalog update or a request to reload the catalog.
// Kind matches the SSE record name. Each kind uses only the fields declared
// in its variant.
type SessionCatalogEvent struct {
	Kind      string       `json:"kind"`
	Session   *SessionInfo `json:"session,omitempty"`
	SessionID string       `json:"sessionId,omitempty"`
}

// SessionCatalogCreatedEvent carries the complete new catalog entry.
type SessionCatalogCreatedEvent struct {
	Session SessionInfo `json:"session"`
}

// SessionCatalogUpdatedEvent carries the complete replacement catalog entry.
type SessionCatalogUpdatedEvent struct {
	Session SessionInfo `json:"session"`
}

// SessionCatalogDeletedEvent carries the ID of the removed catalog entry.
type SessionCatalogDeletedEvent struct {
	SessionID string `json:"sessionId"`
}

// SessionCatalogChangedEvent carries no delta; clients reload the catalog.
type SessionCatalogChangedEvent struct{}

// UnionVariants declares the complete wire variants for contract generation.
func (SessionCatalogEvent) UnionVariants() []UnionVariant {
	return []UnionVariant{
		{Kind: SessionCatalogEventCreated, Payload: SessionCatalogCreatedEvent{}},
		{Kind: SessionCatalogEventUpdated, Payload: SessionCatalogUpdatedEvent{}},
		{Kind: SessionCatalogEventDeleted, Payload: SessionCatalogDeletedEvent{}},
		{Kind: SessionCatalogEventChanged, Payload: SessionCatalogChangedEvent{}},
	}
}

// Validate checks the event's kind and fields.
func (e SessionCatalogEvent) Validate() error {
	switch e.Kind {
	case SessionCatalogEventCreated, SessionCatalogEventUpdated:
		if e.Session == nil || e.SessionID != "" {
			return errors.New("session catalog create or update requires only a session projection")
		}
		if e.Session.Temporary || !identifier.Valid(e.Session.ID, "session_") {
			return errors.New("session catalog requires a canonical persisted session")
		}
		return e.Session.Validate()
	case SessionCatalogEventDeleted:
		if e.Session != nil {
			return errors.New("session catalog deletion requires only a session ID")
		}
		return (SessionDeleted{SessionID: e.SessionID}).Validate()
	case SessionCatalogEventChanged:
		if e.Session != nil || e.SessionID != "" {
			return errors.New("session catalog reload must not carry session data")
		}
		return nil
	default:
		return fmt.Errorf("unknown session catalog event kind %q", e.Kind)
	}
}
