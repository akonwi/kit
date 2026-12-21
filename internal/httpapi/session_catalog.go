package httpapi

import protocol "github.com/akonwi/kit/api/contract"

const (
	// SessionCreatedRecord publishes the catalog entry for a new session.
	SessionCreatedRecord = protocol.SessionCatalogEventCreated
	// SessionUpdatedRecord publishes the replacement catalog entry for a session.
	SessionUpdatedRecord = protocol.SessionCatalogEventUpdated
	// SessionCatalogChangedRecord tells the client to reload the catalog.
	SessionCatalogChangedRecord = protocol.SessionCatalogEventChanged
)

// MaxSessionCatalogEventRecordBytes bounds one encoded session catalog record.
const MaxSessionCatalogEventRecordBytes = 256 << 10

// StreamSessionCatalogEvents starts each subscription with a reload notice,
// then pushes catalog deltas as entries are created, updated, or deleted. A
// reload notice may also replace deltas when they are unavailable. The stream
// is nonresumable; every connection starts fresh without replay. Servers that
// predate it answer with an unrouted 404.
var StreamSessionCatalogEvents = StreamOperation[ServerPath, protocol.SessionCatalogEvent]{
	ID: "streamSessionCatalogEvents", Tag: "sessions", Path: "/v1/session-catalog/events",
	Records:        []string{SessionCreatedRecord, SessionUpdatedRecord, SessionDeletedRecord, SessionCatalogChangedRecord},
	MaxRecordBytes: MaxSessionCatalogEventRecordBytes,
	PayloadKind:    func(event protocol.SessionCatalogEvent) string { return event.Kind },
	Validate:       protocol.SessionCatalogEvent.Validate,
	Oversize: &StreamRecord[protocol.SessionCatalogEvent]{
		Name: SessionCatalogChangedRecord, Payload: protocol.SessionCatalogEvent{Kind: SessionCatalogChangedRecord},
	},
	Errors: lifecycleErrors(404, 503, 500),
}
