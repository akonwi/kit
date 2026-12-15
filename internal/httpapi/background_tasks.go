package httpapi

import (
	"net/http"

	protocol "github.com/akonwi/kit/api/contract"
)

// BackgroundTaskPath names one background task of a session.
type BackgroundTaskPath struct {
	SessionID string `path:"sessionID"`
	TaskID    string `path:"taskID"`
}

// BackgroundTaskLogPath names a range of a background task's log: up to
// Limit bytes, protocol.MaxBackgroundTaskLogChunk by default and at most,
// from byte Offset.
type BackgroundTaskLogPath struct {
	SessionID string `path:"sessionID"`
	TaskID    string `path:"taskID"`
	Offset    int64  `query:"offset,omitempty"`
	Limit     int    `query:"limit,omitempty"`
}

// DeleteSessionParams names a session to delete. CancelTasks confirms
// cancelling its running background tasks; without it, deleting a session
// that runs tasks is refused with conflict (ADR 0091).
type DeleteSessionParams struct {
	SessionID   string `path:"sessionID"`
	CancelTasks bool   `query:"cancelTasks,omitempty"`
}

func backgroundTaskErrors() []ErrorResponse {
	return lifecycleErrors(400, 404, 503, 500)
}

var (
	// QueryBackgroundTasks lists background tasks across sessions, or within
	// the named ones, filtered and paged (ADR 0091).
	QueryBackgroundTasks = Operation[ServerPath, protocol.BackgroundTaskQuery, protocol.BackgroundTaskPage]{
		ID: "queryBackgroundTasks", Tag: "tasks", Method: http.MethodPost, Path: "/v1/background-tasks/query", Success: http.StatusOK,
		Errors: lifecycleErrors(400, 413, 503, 500),
	}
	// GetBackgroundTask reads one background task of a session.
	GetBackgroundTask = Operation[BackgroundTaskPath, NoBody, protocol.BackgroundTask]{
		ID: "getBackgroundTask", Tag: "tasks", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/background-tasks/{taskID}", Success: http.StatusOK,
		Errors: backgroundTaskErrors(),
	}
	// CancelBackgroundTask stops a running background task on behalf of a
	// person and returns it once it settles. A settled task is returned
	// unchanged.
	CancelBackgroundTask = Operation[BackgroundTaskPath, NoBody, protocol.BackgroundTask]{
		ID: "cancelBackgroundTask", Tag: "tasks", Method: http.MethodPost, Path: "/v1/sessions/{sessionID}/background-tasks/{taskID}/cancel", Success: http.StatusOK,
		Errors: backgroundTaskErrors(),
	}
	// ReadBackgroundTaskLog reads a background task's log from a byte offset.
	ReadBackgroundTaskLog = Operation[BackgroundTaskLogPath, NoBody, protocol.BackgroundTaskLog]{
		ID: "readBackgroundTaskLog", Tag: "tasks", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/background-tasks/{taskID}/log", Success: http.StatusOK,
		Errors: backgroundTaskErrors(),
	}
)
