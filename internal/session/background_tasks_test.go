package session_test

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/session"
)

// toolCallTo is a model call of one tool.
func toolCallTo(callID, name string, arguments map[string]any) droids.AssistantMessage {
	raw, _ := json.Marshal(arguments)
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse,
		Content: []droids.AssistantContent{droids.ToolCall{ID: droids.ToolCallID(callID), Name: name, Arguments: raw}}}
}

// taskResultTexts returns the task outcomes a model call read, each as the
// model read it.
func taskResultTexts(request droids.Request) []string {
	var outcomes []string
	for _, message := range request.Messages {
		boundary, ok := message.(droids.ContextMessage)
		if !ok || boundary.Kind != bgtask.BoundaryKind {
			continue
		}
		var parts []string
		for _, content := range boundary.Content {
			if input, ok := content.(droids.TextInput); ok {
				parts = append(parts, input.Text)
			}
		}
		outcomes = append(outcomes, strings.Join(parts, "\n"))
	}
	return outcomes
}

// lastToolResult returns the text of the last result of tool a model call
// read, and whether it was an error.
func lastToolResult(t *testing.T, request droids.Request, tool string) (string, bool) {
	t.Helper()
	for index := len(request.Messages) - 1; index >= 0; index-- {
		result, ok := request.Messages[index].(droids.ToolResultMessage)
		if !ok || result.ToolName != tool {
			continue
		}
		var parts []string
		for _, content := range result.Content {
			if value, ok := content.(droids.TextContent); ok {
				parts = append(parts, value.Text)
			}
		}
		return strings.Join(parts, ""), result.IsError
	}
	t.Fatalf("the model read no %s result", tool)
	return "", false
}

// sessionTasks lists sessionID's background tasks, newest first.
func (h *peerHarness) sessionTasks(sessionID string) []bgtask.Task {
	h.t.Helper()
	page, err := h.manager.QueryBackgroundTasks(h.t.Context(), bgtask.Query{SessionIDs: []string{sessionID}})
	if err != nil {
		h.t.Fatal(err)
	}
	return page.Tasks
}

// waitTask waits until sessionID's only task satisfies done.
func (h *peerHarness) waitTask(sessionID string, done func(bgtask.Task) bool) bgtask.Task {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		tasks := h.sessionTasks(sessionID)
		if len(tasks) == 1 && done(tasks[0]) {
			return tasks[0]
		}
		if time.Now().After(deadline) {
			h.t.Fatalf("session %s tasks = %+v", sessionID, tasks)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// gatedCommand runs body once the file gate exists.
func gatedCommand(gate, body string) string {
	return "while [ ! -e '" + gate + "' ]; do sleep 0.02; done; " + body
}

func TestABackgroundTaskOutcomeStartsATurnInAnIdleSession(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	gate := filepath.Join(t.TempDir(), "go")
	command := gatedCommand(gate, `printf 'one\ntwo\n'; exit 3`)
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 1:
			return toolCallTo("call_start", "bash", map[string]any{"command": command, "background": "tests"})
		case 3:
			return toolCallTo("call_result", "tasks", map[string]any{"action": "result", "key": "tests"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Run the tests in the background."); err != nil {
		t.Fatal(err)
	}
	started := h.sessionTasks(worker.ID)
	if len(started) != 1 || started[0].Key != "tests" || started[0].Status != bgtask.StatusRunning {
		t.Fatalf("tasks after the turn = %+v", started)
	}
	if got, isError := lastToolResult(t, h.providers.sessionRequests(worker.ID)[1], "bash"); isError ||
		got != `Started task "tests" in the background. Output: `+started[0].LogPath {
		t.Fatalf("bash result = %q (error %v)", got, isError)
	}
	if info, err := os.Stat(filepath.Dir(started[0].LogPath)); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("log directory = %v, %v", info, err)
	}

	if err := os.WriteFile(gate, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 4)
	task := h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
	if task.Status != bgtask.StatusCompleted || task.ExitCode == nil || *task.ExitCode != 3 {
		t.Fatalf("settled task = %+v", task)
	}
	requests := h.providers.sessionRequests(worker.ID)
	sentence := bgtask.OutcomeSentence(task, *task.CompletedAt)
	if got, want := taskResultTexts(requests[2]), []string{"[task_result from tests]\n" + sentence}; !equalStrings(got, want) {
		t.Fatalf("outcomes the reaction turn read = %q, want %q", got, want)
	}
	if got, isError := lastToolResult(t, requests[3], "tasks"); isError || got != sentence+"\nLog: "+task.LogPath+"\nOutput:\none\ntwo" {
		t.Fatalf("tasks result = %q (error %v)", got, isError)
	}
}

func TestABackgroundTaskOutcomeReachesABusyTurnAtItsNextModelCall(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	gate := filepath.Join(t.TempDir(), "go")
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 1:
			return toolCallTo("call_start", "bash", map[string]any{"command": gatedCommand(gate, "true"), "background": "build"})
		case 2:
			// The turn is still running when the task settles and its
			// outcome is recorded.
			if err := os.WriteFile(gate, nil, 0o600); err != nil {
				t.Error(err)
			}
			h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
			return toolCallTo("call_ls", "ls", map[string]any{})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Build in the background."); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 3)
	task := h.sessionTasks(worker.ID)[0]
	requests := h.providers.sessionRequests(worker.ID)
	if len(requests) != 3 {
		t.Fatalf("model calls = %d, want 3", len(requests))
	}
	want := []string{"[task_result from build]\n" + bgtask.OutcomeSentence(task, *task.CompletedAt)}
	if got := taskResultTexts(requests[2]); !equalStrings(got, want) {
		t.Fatalf("outcomes the third call read = %q, want %q", got, want)
	}
}

func TestATaskKeyNamesOneRunningTaskAndTheModelCancelsIt(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 1:
			return toolCallTo("call_start", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		case 2:
			return toolCallTo("call_again", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		case 3:
			return toolCallTo("call_cancel", "tasks", map[string]any{"action": "cancel", "key": "dev"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start the dev server."); err != nil {
		t.Fatal(err)
	}
	requests := h.providers.sessionRequests(worker.ID)
	if got, isError := lastToolResult(t, requests[2], "bash"); !isError || got != `Error: a running task already uses this key: "dev"` {
		t.Fatalf("second start = %q (error %v)", got, isError)
	}
	// The cancel's result reported the outcome, so it counts as delivered
	// once the turn that holds the result has ended.
	task := h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
	if task.Status != bgtask.StatusCancelled || task.CancelledBy != bgtask.CancelledByAgent {
		t.Fatalf("cancelled task = %+v", task)
	}
	want := bgtask.OutcomeSentence(task, *task.CompletedAt) + "\nLog: " + task.LogPath
	if got, isError := lastToolResult(t, requests[3], "tasks"); isError || got != want {
		t.Fatalf("cancel result = %q (error %v), want %q", got, isError, want)
	}
	// Regression: a model's own cancel was followed by a task_result turn.
	if calls := len(h.providers.sessionRequests(worker.ID)); calls != 4 {
		t.Fatalf("model calls = %d, want 4", calls)
	}
}

func TestDeletingASessionWithRunningTasksNeedsConfirmation(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return toolCallTo("call_start", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start the dev server."); err != nil {
		t.Fatal(err)
	}
	task := h.sessionTasks(worker.ID)[0]
	count, err := h.manager.ActivityCount(t.Context())
	if err != nil || count != (session.ActivityCount{Working: 1}) {
		t.Fatalf("activity while a task runs = %+v, %v", count, err)
	}
	if err := h.manager.Delete(t.Context(), worker.ID); !errors.Is(err, session.ErrTasksRunning) {
		t.Fatalf("Delete error = %v, want ErrTasksRunning", err)
	}
	if err := h.manager.DeleteWithOptions(t.Context(), worker.ID, session.DeleteOptions{CancelTasks: true}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Dir(task.LogPath)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("task logs after deletion: %v", err)
	}
	if tasks := h.sessionTasks(worker.ID); len(tasks) != 0 {
		t.Fatalf("tasks after deletion = %+v", tasks)
	}
	count, err = h.manager.ActivityCount(t.Context())
	if err != nil || count != (session.ActivityCount{}) {
		t.Fatalf("activity after deletion = %+v, %v", count, err)
	}
}

func TestAServerStopInterruptsTasksAndTheirOutcomesArriveWhenTheSessionLoads(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return toolCallTo("call_start", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start the dev server."); err != nil {
		t.Fatal(err)
	}
	h.restart()
	task := h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Status.Settled() })
	if task.Status != bgtask.StatusInterrupted || task.Delivered {
		t.Fatalf("task after the stop = %+v", task)
	}
	if err := h.manager.RecoverBackgroundTasks(t.Context()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.manager.Snapshot(t.Context(), worker.ID); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 3)
	want := []string{"[task_result from dev]\n" + bgtask.OutcomeSentence(task, *task.CompletedAt)}
	if got := taskResultTexts(h.providers.sessionRequests(worker.ID)[2]); !equalStrings(got, want) {
		t.Fatalf("outcomes read after loading = %q, want %q", got, want)
	}
	h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
}

// pollTaskEvents returns the first count task events of a stream, or fewer
// if they don't arrive within 10 seconds. It doesn't fail the test, so a
// model responder may call it.
func pollTaskEvents(ctx context.Context, manager *session.Manager, sessionID, streamID string, count int) []session.Event {
	deadline := time.Now().Add(10 * time.Second)
	for {
		var found []session.Event
		page, err := manager.Events(ctx, sessionID, streamID, 0)
		if err != nil || page.ResyncRequired {
			return nil
		}
		for _, event := range page.Events {
			if event.Kind == session.EventTaskStarted || event.Kind == session.EventTaskCompleted {
				found = append(found, event)
			}
		}
		if len(found) >= count || time.Now().After(deadline) {
			return found
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func TestATaskIsListedInTheSnapshotAndItsLifecycleIsStreamed(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	gate := filepath.Join(t.TempDir(), "go")
	var streamed []session.Event
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 1:
			return toolCallTo("call_start", "bash", map[string]any{"command": gatedCommand(gate, "printf 'abcdef'"), "background": "build"})
		case 2:
			snapshot, err := h.manager.Snapshot(ctx, worker.ID)
			if err != nil {
				t.Error(err)
			}
			if len(snapshot.Tasks) != 1 || snapshot.Tasks[0].Key != "build" || snapshot.Tasks[0].Status != bgtask.StatusRunning {
				t.Errorf("snapshot tasks = %+v", snapshot.Tasks)
			}
			if err := os.WriteFile(gate, nil, 0o600); err != nil {
				t.Error(err)
			}
			// The turn's stream carries the task's start and, while the turn
			// still runs, its completion.
			streamed = pollTaskEvents(ctx, h.manager, worker.ID, snapshot.EventStreamID, 2)
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Build in the background."); err != nil {
		t.Fatal(err)
	}
	if len(streamed) != 2 {
		t.Fatalf("task events = %+v", streamed)
	}
	if streamed[0].Kind != session.EventTaskStarted || streamed[0].Task.Status != bgtask.StatusRunning || streamed[0].Task.Key != "build" {
		t.Fatalf("task start event = %+v", streamed[0])
	}
	completed := streamed[1].Task
	if streamed[1].Kind != session.EventTaskCompleted || completed.Status != bgtask.StatusCompleted || completed.ExitCode == nil || *completed.ExitCode != 0 {
		t.Fatalf("task completion event = %+v", streamed[1])
	}

	chunk, err := h.manager.ReadBackgroundTaskLog(t.Context(), worker.ID, completed.ID, 2, 3)
	if err != nil {
		t.Fatal(err)
	}
	if string(chunk.Data) != "cde" || chunk.Offset != 2 || chunk.Size != 6 || !chunk.Settled {
		t.Fatalf("log chunk = %+v (%q)", chunk, chunk.Data)
	}
	if _, err := h.manager.ReadBackgroundTaskLog(t.Context(), worker.ID, completed.ID, 7, 3); !errors.Is(err, bgtask.ErrInvalid) {
		t.Fatalf("reading past the end = %v, want ErrInvalid", err)
	}
	other := h.create("Other")
	if _, err := h.manager.ReadBackgroundTaskLog(t.Context(), other.ID, completed.ID, 0, 3); !errors.Is(err, bgtask.ErrNotFound) {
		t.Fatalf("reading another session's task = %v, want ErrNotFound", err)
	}

	h.waitSettled(worker.ID, 3)
	h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
	snapshot, err := h.manager.Snapshot(t.Context(), worker.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.Tasks) != 0 {
		t.Fatalf("snapshot tasks once delivered = %+v", snapshot.Tasks)
	}
}

func TestAPersonStoppingATaskDeliversItsOutcome(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return toolCallTo("call_start", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start the dev server."); err != nil {
		t.Fatal(err)
	}
	task := h.sessionTasks(worker.ID)[0]
	stopped, err := h.manager.StopBackgroundTask(t.Context(), worker.ID, task.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stopped.Status != bgtask.StatusCancelled || stopped.CancelledBy != bgtask.CancelledByUser {
		t.Fatalf("stopped task = %+v", stopped)
	}
	h.waitSettled(worker.ID, 3)
	want := []string{"[task_result from dev]\n" + bgtask.OutcomeSentence(stopped, *stopped.CompletedAt)}
	if got := taskResultTexts(h.providers.sessionRequests(worker.ID)[2]); !equalStrings(got, want) {
		t.Fatalf("outcomes read = %q, want %q", got, want)
	}
}

func TestAModelCancelThatCannotReportDeliversTheOutcome(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return toolCallTo("call_start", "bash", map[string]any{"command": "sleep 30", "background": "stubborn"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start it."); err != nil {
		t.Fatal(err)
	}
	// The cancel's call ends before the task settles, so its result never
	// reports the outcome.
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := session.AgentCancel(ctx, h.manager, h.sessionTasks(worker.ID)[0]); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancel error = %v, want context.Canceled", err)
	}
	h.waitSettled(worker.ID, 3)
	task := h.waitTask(worker.ID, func(task bgtask.Task) bool { return task.Delivered })
	if task.Status != bgtask.StatusCancelled || task.CancelledBy != bgtask.CancelledByAgent {
		t.Fatalf("task = %+v", task)
	}
	want := []string{"[task_result from stubborn]\n" + bgtask.OutcomeSentence(task, *task.CompletedAt)}
	if got := taskResultTexts(h.providers.sessionRequests(worker.ID)[2]); !equalStrings(got, want) {
		t.Fatalf("outcomes read = %q, want %q", got, want)
	}
}

func TestAReplayedCancelOfASettledTaskLeavesALaterTaskWithItsKeyRunning(t *testing.T) {
	h := newPeerHarness(t)
	worker := h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 1:
			return toolCallTo("call_first", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		case 4:
			return toolCallTo("call_second", "bash", map[string]any{"command": "sleep 30", "background": "dev"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start the dev server."); err != nil {
		t.Fatal(err)
	}
	first := h.sessionTasks(worker.ID)[0]
	if _, err := h.manager.StopBackgroundTask(t.Context(), worker.ID, first.ID); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 3)
	call := droids.ToolContext{TurnID: "turn_cancel", ToolCallID: "call_cancel"}
	cancelled, err := h.manager.CancelTask(t.Context(), worker.ID, call, bgtask.Selector{Key: "dev"})
	if err != nil || cancelled.ID != first.ID || cancelled.CancelledBy != bgtask.CancelledByUser {
		t.Fatalf("cancel = %+v, %v", cancelled, err)
	}
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Start it again."); err != nil {
		t.Fatal(err)
	}
	replayed, err := h.manager.CancelTask(t.Context(), worker.ID, call, bgtask.Selector{Key: "dev"})
	if err != nil || replayed.ID != first.ID {
		t.Fatalf("replayed cancel = %+v, %v; want the first task", replayed, err)
	}
	second, err := h.manager.TaskResult(t.Context(), worker.ID, bgtask.Selector{Key: "dev"})
	if err != nil || second.Task.ID == first.ID || second.Task.Status != bgtask.StatusRunning {
		t.Fatalf("later task = %+v, %v", second.Task, err)
	}
}
