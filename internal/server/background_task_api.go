package server

import (
	"context"
	"errors"
	"net/http"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/httpapi"
)

// QueryBackgroundTasks lists one page of the background tasks query matches.
func (s runtimeSessionService) QueryBackgroundTasks(ctx context.Context, input protocol.BackgroundTaskQuery) (protocol.BackgroundTaskPage, error) {
	query, err := backgroundTaskQuery(input)
	if err != nil {
		return protocol.BackgroundTaskPage{}, err
	}
	page, err := s.manager.QueryBackgroundTasks(ctx, query)
	if err != nil {
		return protocol.BackgroundTaskPage{}, err
	}
	result := protocol.BackgroundTaskPage{Tasks: make([]protocol.BackgroundTask, 0, len(page.Tasks)), NextCursor: page.NextCursor}
	for _, task := range page.Tasks {
		result.Tasks = append(result.Tasks, projectBackgroundTask(task))
	}
	return result, nil
}

// BackgroundTask reads one of a session's background tasks.
func (s runtimeSessionService) BackgroundTask(ctx context.Context, sessionID, taskID string) (protocol.BackgroundTask, error) {
	task, err := s.manager.GetBackgroundTask(ctx, sessionID, taskID)
	if err != nil {
		return protocol.BackgroundTask{}, err
	}
	return projectBackgroundTask(task), nil
}

// CancelBackgroundTask stops one of a session's background tasks for a
// person and returns it once it settles.
func (s runtimeSessionService) CancelBackgroundTask(ctx context.Context, sessionID, taskID string) (protocol.BackgroundTask, error) {
	task, err := s.manager.StopBackgroundTask(ctx, sessionID, taskID)
	if err != nil {
		return protocol.BackgroundTask{}, err
	}
	return projectBackgroundTask(task), nil
}

// BackgroundTaskLog reads a range of a background task's log.
func (s runtimeSessionService) BackgroundTaskLog(ctx context.Context, sessionID, taskID string, offset int64, limit int) (protocol.BackgroundTaskLog, error) {
	chunk, err := s.manager.ReadBackgroundTaskLog(ctx, sessionID, taskID, offset, limit)
	if err != nil {
		return protocol.BackgroundTaskLog{}, err
	}
	return protocol.BackgroundTaskLog{
		Data: chunk.Data, Offset: chunk.Offset, NextOffset: chunk.Offset + int64(len(chunk.Data)),
		Size: chunk.Size, Settled: chunk.Settled,
	}, nil
}

// backgroundTaskQuery converts a wire query; Normalize checks it fully.
func backgroundTaskQuery(input protocol.BackgroundTaskQuery) (bgtask.Query, error) {
	query := bgtask.Query{
		SessionIDs: input.SessionIDs, Keys: input.Keys, KeyPrefix: input.KeyPrefix, Text: input.Query,
		State: bgtask.State(input.State), Delivered: input.Delivered, Order: bgtask.Order(input.Order),
		Limit: input.Limit, Cursor: input.Cursor,
	}
	for _, outcome := range input.Outcomes {
		query.Outcomes = append(query.Outcomes, bgtask.Outcome(outcome))
	}
	for _, bound := range []struct {
		value  string
		target **time.Time
	}{
		{input.StartedAfter, &query.StartedAfter}, {input.StartedBefore, &query.StartedBefore},
		{input.SettledAfter, &query.SettledAfter}, {input.SettledBefore, &query.SettledBefore},
	} {
		if bound.value == "" {
			continue
		}
		at, err := time.Parse(time.RFC3339Nano, bound.value)
		if err != nil {
			return bgtask.Query{}, bgtask.ErrInvalid
		}
		*bound.target = &at
	}
	return query, nil
}

func projectBackgroundTask(task bgtask.Task) protocol.BackgroundTask {
	status := protocol.BackgroundTaskStatus(task.Status)
	if task.Status == bgtask.StatusStarting {
		status = protocol.BackgroundTaskRunning
	}
	result := protocol.BackgroundTask{
		ID: task.ID, SessionID: task.SessionID, Key: task.Key, Command: task.Command, CWD: task.CWD,
		Status: status, Outcome: protocol.BackgroundTaskOutcome(task.Outcome()), ExitCode: cloneTaskExitCode(task.ExitCode),
		Signal: task.Signal, CancelledBy: protocol.BackgroundTaskCancelledBy(task.CancelledBy),
		TimeoutMS: task.Timeout.Milliseconds(), ErrorMessage: task.ErrorMessage, LogPath: task.LogPath,
		Delivered: task.Delivered, StartedAt: task.StartedAt.UTC().Format(time.RFC3339Nano),
	}
	if task.CompletedAt != nil {
		result.CompletedAt = task.CompletedAt.UTC().Format(time.RFC3339Nano)
	}
	return result
}

func cloneTaskExitCode(code *int) *int {
	if code == nil {
		return nil
	}
	value := *code
	return &value
}

// backgroundTaskAPIError projects task failures onto the declared errors.
func backgroundTaskAPIError(err error) error {
	switch {
	case errors.Is(err, bgtask.ErrInvalid):
		return httpapi.NewAPIError(http.StatusBadRequest, httpapi.ErrorInvalidRequest, "invalid background task request", nil)
	case errors.Is(err, bgtask.ErrNotFound):
		return httpapi.NewAPIError(http.StatusNotFound, httpapi.ErrorNotFound, "background task not found", nil)
	case errors.Is(err, bgtask.ErrUnavailable):
		return httpapi.NewAPIError(http.StatusServiceUnavailable, httpapi.ErrorUnavailable, "background tasks are unavailable", nil)
	}
	return lifecycleAPIError(err)
}

// registerBackgroundTaskRoutes serves the background task operations
// (ADR 0091).
func registerBackgroundTaskRoutes(mux *http.ServeMux, options httpapi.ServeOptions, service sessionService) {
	httpapi.Handle(mux, options, httpapi.QueryBackgroundTasks, func(ctx context.Context, _ httpapi.ServerPath, input protocol.BackgroundTaskQuery) (protocol.BackgroundTaskPage, error) {
		if err := input.Validate(); err != nil {
			return protocol.BackgroundTaskPage{}, invalidAPIError()
		}
		page, err := service.QueryBackgroundTasks(ctx, input)
		if err != nil {
			return protocol.BackgroundTaskPage{}, backgroundTaskAPIError(err)
		}
		if err := page.Validate(); err != nil {
			return protocol.BackgroundTaskPage{}, internalAPIError()
		}
		return page, nil
	})
	httpapi.Handle(mux, options, httpapi.GetBackgroundTask, func(ctx context.Context, params httpapi.BackgroundTaskPath, _ httpapi.NoBody) (protocol.BackgroundTask, error) {
		task, err := service.BackgroundTask(ctx, params.SessionID, params.TaskID)
		if err != nil {
			return protocol.BackgroundTask{}, backgroundTaskAPIError(err)
		}
		if err := task.Validate(); err != nil {
			return protocol.BackgroundTask{}, internalAPIError()
		}
		return task, nil
	})
	httpapi.Handle(mux, options, httpapi.CancelBackgroundTask, func(ctx context.Context, params httpapi.BackgroundTaskPath, _ httpapi.NoBody) (protocol.BackgroundTask, error) {
		task, err := service.CancelBackgroundTask(ctx, params.SessionID, params.TaskID)
		if err != nil {
			return protocol.BackgroundTask{}, backgroundTaskAPIError(err)
		}
		if err := task.Validate(); err != nil {
			return protocol.BackgroundTask{}, internalAPIError()
		}
		return task, nil
	})
	httpapi.Handle(mux, options, httpapi.ReadBackgroundTaskLog, func(ctx context.Context, params httpapi.BackgroundTaskLogPath, _ httpapi.NoBody) (protocol.BackgroundTaskLog, error) {
		if params.Offset < 0 || params.Limit < 0 || params.Limit > protocol.MaxBackgroundTaskLogChunk {
			return protocol.BackgroundTaskLog{}, invalidAPIError()
		}
		if params.Limit == 0 {
			params.Limit = protocol.MaxBackgroundTaskLogChunk
		}
		chunk, err := service.BackgroundTaskLog(ctx, params.SessionID, params.TaskID, params.Offset, params.Limit)
		if err != nil {
			return protocol.BackgroundTaskLog{}, backgroundTaskAPIError(err)
		}
		if err := chunk.Validate(); err != nil {
			return protocol.BackgroundTaskLog{}, internalAPIError()
		}
		return chunk, nil
	})
}
