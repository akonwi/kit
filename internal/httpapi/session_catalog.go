package httpapi

import protocol "github.com/akonwi/kit/api/contract"

// SessionCatalogChangedRecord is the only record of the session catalog stream.
const SessionCatalogChangedRecord = "session.catalog.changed"

// MaxSessionCatalogChangedRecordBytes bounds one encoded catalog notification.
const MaxSessionCatalogChangedRecordBytes = 1 << 10

// StreamSessionCatalogEvents sends a catalog invalidation when a subscription
// opens and after subsequent invalidations, which may be coalesced. Each
// record tells the client to refresh its catalog, not to apply a delta. The
// stream is nonresumable; every connection starts fresh without replay.
// Servers that predate it answer with an unrouted 404.
var StreamSessionCatalogEvents = StreamOperation[ServerPath, protocol.SessionCatalogChanged]{
	ID: "streamSessionCatalogEvents", Tag: "sessions", Path: "/v1/session-catalog/events",
	Records: []string{SessionCatalogChangedRecord}, MaxRecordBytes: MaxSessionCatalogChangedRecordBytes,
	Validate: protocol.SessionCatalogChanged.Validate,
	Errors:   lifecycleErrors(404, 503, 500),
}
