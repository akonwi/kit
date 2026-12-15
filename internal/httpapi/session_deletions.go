package httpapi

import (
	"net/http"

	protocol "github.com/akonwi/kit/api/contract"
)

// SessionDeletedRecord is the only record of the server event stream.
const SessionDeletedRecord = "session.deleted"

// MaxSessionDeletedRecordBytes bounds one encoded session deletion record.
const MaxSessionDeletedRecordBytes = 1 << 10

var (
	// StreamServerEvents pushes the server-scoped events that happen after
	// the stream opens: a session.deleted record for each persisted session
	// whose deletion commits (ADR 0089). The server subscribes before the
	// response starts. It sends nothing on connect and does not resume or
	// replay; a client that reconnects looks up the deletions it may have
	// missed. Servers that predate it answer with an unrouted 404.
	StreamServerEvents = StreamOperation[ServerPath, protocol.SessionDeleted]{
		ID: "streamServerEvents", Tag: "sessions", Path: "/v1/events",
		Records: []string{SessionDeletedRecord}, MaxRecordBytes: MaxSessionDeletedRecordBytes,
		Validate: protocol.SessionDeleted.Validate,
		Errors: []ErrorResponse{
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusServiceUnavailable, Codes: []ErrorCode{ErrorUnavailable}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
	// LookupSessionDeletions reports which of the named sessions were
	// permanently deleted, from the server's durable reservation of deleted
	// IDs (ADR 0089). Archived, temporary, and unknown sessions are never
	// reported. Servers that predate it answer with an unrouted 404.
	LookupSessionDeletions = Operation[ServerPath, protocol.SessionDeletionLookupInput, protocol.SessionDeletionLookupResult]{
		ID: "lookupSessionDeletions", Tag: "sessions", Method: http.MethodPost, Path: "/v1/session-deletions/lookup", Success: http.StatusOK,
		Errors: lifecycleErrors(400, 404, 413, 503, 500),
	}
)
