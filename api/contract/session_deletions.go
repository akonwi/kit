package contract

import (
	"errors"

	"github.com/akonwi/kit/internal/identifier"
)

// MaxSessionDeletionLookup bounds the session IDs one deletion lookup names
// (ADR 0089).
const MaxSessionDeletionLookup = 256

// SessionDeleted announces that a persisted session was permanently deleted
// (ADR 0089). It names only the session: a client that knew the session lets
// go of it, and one that didn't ignores it.
type SessionDeleted struct {
	SessionID string `json:"sessionId"`
}

// Validate checks the deleted session's identity.
func (d SessionDeleted) Validate() error {
	if !identifier.Valid(d.SessionID, "session_") {
		return errors.New("session deletion names an invalid session")
	}
	return nil
}

// SessionDeletionLookupInput names sessions a client knows of, to learn which
// of them were deleted while it wasn't listening.
type SessionDeletionLookupInput struct {
	SessionIDs []string `json:"sessionIds"`
}

// Validate checks that the lookup names 1 to MaxSessionDeletionLookup valid
// session IDs.
func (i SessionDeletionLookupInput) Validate() error {
	if len(i.SessionIDs) == 0 || len(i.SessionIDs) > MaxSessionDeletionLookup {
		return errors.New("a session deletion lookup names 1 to 256 sessions")
	}
	for _, id := range i.SessionIDs {
		if !identifier.Valid(id, "session_") {
			return errors.New("a session deletion lookup names an invalid session")
		}
	}
	return nil
}

// SessionDeletionLookupResult lists, in ID order, the looked-up sessions that
// were permanently deleted. Deleted IDs are never reused, so it proves their
// deletion. A session it omits exists, is archived or temporary, or was never
// known to the server; none of those is a deletion.
type SessionDeletionLookupResult struct {
	Deleted []string `json:"deleted"`
}

// Validate checks that the result lists at most MaxSessionDeletionLookup
// distinct valid session IDs.
func (r SessionDeletionLookupResult) Validate() error {
	if r.Deleted == nil || len(r.Deleted) > MaxSessionDeletionLookup {
		return errors.New("session deletion lookup result is malformed")
	}
	seen := make(map[string]struct{}, len(r.Deleted))
	for _, id := range r.Deleted {
		if !identifier.Valid(id, "session_") {
			return errors.New("session deletion lookup result names an invalid session")
		}
		if _, ok := seen[id]; ok {
			return errors.New("session deletion lookup result repeats a session")
		}
		seen[id] = struct{}{}
	}
	return nil
}

// ValidateFor checks the result and that it names only sessions the input
// asked about.
func (r SessionDeletionLookupResult) ValidateFor(input SessionDeletionLookupInput) error {
	if err := r.Validate(); err != nil {
		return err
	}
	asked := make(map[string]struct{}, len(input.SessionIDs))
	for _, id := range input.SessionIDs {
		asked[id] = struct{}{}
	}
	for _, id := range r.Deleted {
		if _, ok := asked[id]; !ok {
			return errors.New("session deletion lookup result names a session that wasn't asked about")
		}
	}
	return nil
}
