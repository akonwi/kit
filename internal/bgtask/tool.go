package bgtask

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/akonwi/kit/droids"
)

// ToolName is the model-facing name of the tasks tool.
const ToolName = "tasks"

// toolDescription tells the model what each action does.
const toolDescription = "List, read and cancel this session's background tasks, which `bash` starts with `background`. " +
	"Actions: list finds tasks with optional filters and returns one page, newest first; " +
	"result returns a task's outcome with the end of its output (status only while it runs); " +
	"cancel stops a running task and returns its outcome. " +
	"result and cancel take a key, meaning the most recent task under it, or an id from list, for an earlier task under a reused key. " +
	"Read a task's whole log with read."

// NewTool returns the tasks tool bound to sessionID.
func NewTool(service Service, sessionID string, now func() time.Time) (droids.AnyTool, error) {
	if service == nil {
		return nil, errors.New("background task service is required")
	}
	if now == nil {
		now = time.Now
	}
	stringArray := func(description string, values ...string) map[string]any {
		items := map[string]any{"type": "string"}
		if len(values) > 0 {
			items["enum"] = values
		}
		return map[string]any{"type": "array", "items": items, "description": description}
	}
	timestamp := func(description string) map[string]any {
		return map[string]any{"type": "string", "description": description + " (RFC 3339)."}
	}
	return droids.NewTool(droids.Tool[toolArguments]{
		Name:        ToolName,
		Description: toolDescription,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"action":        map[string]any{"type": "string", "enum": []string{"list", "result", "cancel"}},
				"key":           map[string]any{"type": "string", "description": "For result and cancel: the task key."},
				"id":            map[string]any{"type": "string", "description": "For result and cancel: a task ID from list."},
				"keys":          stringArray("For list: match any of these keys exactly."),
				"keyPrefix":     map[string]any{"type": "string", "description": "For list: match keys that start with this, such as build:."},
				"query":         map[string]any{"type": "string", "description": "For list: a substring of the key or command, ignoring ASCII case."},
				"state":         map[string]any{"type": "string", "enum": []string{string(StateRunning), string(StateSettled)}, "description": "For list: running or settled tasks."},
				"outcomes":      stringArray("For list: match any of these outcomes.", string(OutcomeSucceeded), string(OutcomeFailed), string(OutcomeTimedOut), string(OutcomeCancelled), string(OutcomeInterrupted)),
				"startedAfter":  timestamp("For list: started after this time"),
				"startedBefore": timestamp("For list: started before this time"),
				"settledAfter":  timestamp("For list: ended after this time"),
				"settledBefore": timestamp("For list: ended before this time"),
				"order":         map[string]any{"type": "string", "enum": []string{string(OrderNewest), string(OrderOldest)}, "description": "For list: by start time, newest first by default."},
				"limit":         map[string]any{"type": "integer", "minimum": 1, "maximum": MaxPageSize, "description": fmt.Sprintf("For list: tasks per page, %d by default.", DefaultPageSize)},
				"cursor":        map[string]any{"type": "string", "description": "For list: the nextCursor of the previous page."},
			},
			"required": []string{"action"}, "additionalProperties": false,
		},
		Mode: droids.ModeSequential,
		Execute: func(ctx context.Context, call droids.ToolContext, args toolArguments, _ droids.ToolUpdate) (droids.ToolResult, error) {
			result := execute(ctx, service, sessionID, call, args, now)
			if result.IsError && ctx.Err() != nil {
				return droids.ToolResult{}, ctx.Err()
			}
			return result, nil
		},
	})
}

type toolArguments struct {
	Action        string   `json:"action"`
	Key           string   `json:"key,omitempty"`
	ID            string   `json:"id,omitempty"`
	Keys          []string `json:"keys,omitempty"`
	KeyPrefix     string   `json:"keyPrefix,omitempty"`
	Query         string   `json:"query,omitempty"`
	State         string   `json:"state,omitempty"`
	Outcomes      []string `json:"outcomes,omitempty"`
	StartedAfter  string   `json:"startedAfter,omitempty"`
	StartedBefore string   `json:"startedBefore,omitempty"`
	SettledAfter  string   `json:"settledAfter,omitempty"`
	SettledBefore string   `json:"settledBefore,omitempty"`
	Order         string   `json:"order,omitempty"`
	Limit         int      `json:"limit,omitempty"`
	Cursor        string   `json:"cursor,omitempty"`
}

// listedTask is one task as list reports it to the model.
type listedTask struct {
	ID          string `json:"id"`
	Key         string `json:"key"`
	Command     string `json:"command"`
	Status      Status `json:"status"`
	Outcome     string `json:"outcome,omitempty"`
	ExitCode    *int   `json:"exitCode,omitempty"`
	Signal      string `json:"signal,omitempty"`
	CancelledBy string `json:"cancelledBy,omitempty"`
	StartedAt   string `json:"startedAt"`
	CompletedAt string `json:"completedAt,omitempty"`
	Duration    string `json:"duration"`
	LogPath     string `json:"logPath"`
}

type listResponse struct {
	Tasks      []listedTask `json:"tasks"`
	NextCursor string       `json:"nextCursor,omitempty"`
}

func execute(ctx context.Context, service Service, sessionID string, call droids.ToolContext, args toolArguments, now func() time.Time) droids.ToolResult {
	switch args.Action {
	case "list":
		query, err := args.query(sessionID)
		if err != nil {
			return toolError(err)
		}
		page, err := service.ListTasks(ctx, sessionID, query)
		if err != nil {
			return toolError(err)
		}
		response := listResponse{Tasks: make([]listedTask, 0, len(page.Tasks)), NextCursor: page.NextCursor}
		at := now()
		for _, task := range page.Tasks {
			response.Tasks = append(response.Tasks, listed(task, at))
		}
		raw, err := json.Marshal(response)
		if err != nil {
			return toolError(err)
		}
		return droids.ToolText(string(raw))
	case "result":
		selector := Selector{Key: strings.TrimSpace(args.Key), ID: strings.TrimSpace(args.ID)}
		if err := selector.Check(); err != nil {
			return toolError(err)
		}
		result, err := service.TaskResult(ctx, sessionID, selector)
		if err != nil {
			return toolError(err)
		}
		return droids.ToolText(ResultText(result, now()))
	case "cancel":
		selector := Selector{Key: strings.TrimSpace(args.Key), ID: strings.TrimSpace(args.ID)}
		if err := selector.Check(); err != nil {
			return toolError(err)
		}
		task, err := service.CancelTask(ctx, sessionID, call, selector)
		if err != nil {
			return toolError(err)
		}
		result := droids.ToolText(OutcomeSentence(task, now()) + "\nLog: " + task.LogPath)
		details, err := droids.EncodeDetails(CancelDetails{Version: 1, Action: "cancel", TaskID: task.ID, Status: task.Status})
		if err != nil {
			return toolError(err)
		}
		result.Details = details
		return result
	default:
		return toolError(fmt.Errorf("%w: unsupported action %q", ErrInvalid, args.Action))
	}
}

// CancelDetails are the versioned details of a cancel action's result. They
// name the task the result reports and the status it reports, so Kit can
// tell whether the model read the task's outcome there.
type CancelDetails struct {
	Version int    `json:"version"`
	Action  string `json:"action"`
	TaskID  string `json:"taskId"`
	Status  Status `json:"status"`
}

// CancelReport returns the details of result if it is the successful result
// of a cancel action.
func CancelReport(result droids.ToolResultMessage) (CancelDetails, bool) {
	if result.ToolName != ToolName || result.IsError || len(result.Details) == 0 {
		return CancelDetails{}, false
	}
	var details CancelDetails
	if err := json.Unmarshal(result.Details, &details); err != nil ||
		details.Version != 1 || details.Action != "cancel" || details.TaskID == "" {
		return CancelDetails{}, false
	}
	return details, true
}

// ResultText is the result action's text: the outcome, the log path, and
// the end of the output.
func ResultText(result Result, now time.Time) string {
	var text strings.Builder
	text.WriteString(OutcomeSentence(result.Task, now))
	text.WriteString("\nLog: ")
	text.WriteString(result.Task.LogPath)
	if !result.Task.Status.Settled() {
		return text.String()
	}
	if result.Tail == "" {
		text.WriteString("\nNo output.")
		return text.String()
	}
	if result.TailShortened {
		text.WriteString("\nLast output (earlier output is in the log):\n")
	} else {
		text.WriteString("\nOutput:\n")
	}
	text.WriteString(result.Tail)
	return text.String()
}

func (args toolArguments) query(sessionID string) (Query, error) {
	query := Query{
		SessionIDs: []string{sessionID}, Keys: args.Keys, KeyPrefix: args.KeyPrefix, Text: args.Query,
		State: State(args.State), Order: Order(args.Order), Limit: args.Limit, Cursor: args.Cursor,
	}
	for _, outcome := range args.Outcomes {
		query.Outcomes = append(query.Outcomes, Outcome(outcome))
	}
	var err error
	for _, field := range []struct {
		name   string
		value  string
		target **time.Time
	}{
		{"startedAfter", args.StartedAfter, &query.StartedAfter},
		{"startedBefore", args.StartedBefore, &query.StartedBefore},
		{"settledAfter", args.SettledAfter, &query.SettledAfter},
		{"settledBefore", args.SettledBefore, &query.SettledBefore},
	} {
		if field.value == "" {
			continue
		}
		parsed, parseErr := time.Parse(time.RFC3339Nano, field.value)
		if parseErr != nil {
			return Query{}, fmt.Errorf("%w: %s must be an RFC 3339 time", ErrInvalid, field.name)
		}
		*field.target = &parsed
	}
	query, err = query.Normalize()
	return query, err
}

func listed(task Task, now time.Time) listedTask {
	entry := listedTask{
		ID: task.ID, Key: task.Key, Command: truncateUTF8(task.Command, MaxListedCommandBytes), Status: task.Status,
		Outcome: string(task.Outcome()), ExitCode: task.ExitCode, Signal: task.Signal, CancelledBy: string(task.CancelledBy),
		StartedAt: task.StartedAt.UTC().Format(time.RFC3339), Duration: FormatDuration(task.Duration(now)), LogPath: task.LogPath,
	}
	if task.Status == StatusStarting {
		entry.Status = StatusRunning
	}
	if task.CompletedAt != nil {
		entry.CompletedAt = task.CompletedAt.UTC().Format(time.RFC3339)
	}
	return entry
}

func toolError(err error) droids.ToolResult {
	result := droids.ToolText(err.Error())
	result.IsError = true
	return result
}
