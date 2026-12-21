package contract

import "errors"

// SessionCatalogChanged tells clients to refresh the session catalog. It is
// sent when a subscription opens and when the catalog is invalidated. It is
// not a delta and does not identify a particular session.
type SessionCatalogChanged struct {
	Changed bool `json:"changed" jsonschema_description:"Always true. Refresh the session catalog. A notification is sent on subscribe and after invalidations; notifications may be coalesced and are not replayed."`
}

// Validate checks that the notification signals an invalidation.
func (c SessionCatalogChanged) Validate() error {
	if !c.Changed {
		return errors.New("session catalog changed must be true")
	}
	return nil
}
