package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/httpapi"
)

// backgroundTaskProviders starts each queued bash call, one per model call,
// and answers "done" once none is left.
type backgroundTaskProviders struct {
	daemonEchoProviders
	mu    sync.Mutex
	calls []string
	// requests counts the model calls that offered tools.
	requests int
}

func (p *backgroundTaskProviders) queue(arguments ...string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.calls = append(p.calls, arguments...)
}

func (p *backgroundTaskProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, fmt.Errorf("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}

func (p *backgroundTaskProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	response := droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: "done"}}}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(request.Tools) > 0 {
		p.requests++
	}
	if len(request.Tools) > 0 && len(p.calls) > 0 {
		arguments := p.calls[0]
		p.calls = p.calls[1:]
		response.StopReason = droids.StopReasonToolUse
		response.Content = []droids.AssistantContent{droids.ToolCall{ID: droids.ToolCallID(fmt.Sprintf("bash_call_%d", len(p.calls))), Name: "bash", Arguments: json.RawMessage(arguments)}}
	}
	return &daemonEchoStream{final: response}
}

func TestClientsListFollowAndStopBackgroundTasks(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	providers := &backgroundTaskProviders{}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, RunOptions{Paths: paths, Providers: providers, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	}()
	defer func() {
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(15 * time.Second):
			t.Error("daemon shutdown blocked")
		}
	}()
	client := localTransport(paths)
	defer client.CloseIdleConnections()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, _, err := client.Probe(t.Context(), true); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("daemon not ready")
		}
		time.Sleep(10 * time.Millisecond)
	}
	created, err := client.CreateSession(t.Context(), protocol.CreateSessionInput{CWD: t.TempDir(), Name: "Worker", Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	providers.queue(
		`{"command":"printf 'hello\\n'; sleep 30","background":"dev"}`,
		`{"command":"sleep 30","background":"watch"}`,
	)
	if _, err := client.Prompt(t.Context(), created.ID, "start the servers"); err != nil {
		t.Fatal(err)
	}

	snapshot, err := client.GetSessionSnapshot(t.Context(), created.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.Tasks) != 2 || snapshot.Tasks[0].Key != "dev" || snapshot.Tasks[1].Key != "watch" ||
		snapshot.Tasks[0].Status != protocol.BackgroundTaskRunning {
		t.Fatalf("snapshot tasks = %+v", snapshot.Tasks)
	}
	dev := snapshot.Tasks[0]
	page, err := client.QueryBackgroundTasks(t.Context(), protocol.BackgroundTaskQuery{SessionIDs: []string{created.ID}, KeyPrefix: "de"})
	if err != nil || len(page.Tasks) != 1 || page.Tasks[0].ID != dev.ID {
		t.Fatalf("query = %+v, %v", page, err)
	}
	if _, err := client.QueryBackgroundTasks(t.Context(), protocol.BackgroundTaskQuery{Cursor: "not a cursor"}); !hasAPIStatus(err, http.StatusBadRequest) {
		t.Fatalf("malformed cursor = %v, want 400", err)
	}

	var log protocol.BackgroundTaskLog
	deadline = time.Now().Add(5 * time.Second)
	for !strings.Contains(string(log.Data), "hello") {
		if log, err = client.ReadBackgroundTaskLog(t.Context(), created.ID, dev.ID, 0, 0); err != nil {
			t.Fatal(err)
		}
		if time.Now().After(deadline) {
			t.Fatalf("log = %+v", log)
		}
		time.Sleep(10 * time.Millisecond)
	}
	if string(log.Data) != "hello\n" || log.NextOffset != 6 || log.Size != 6 || log.Settled {
		t.Fatalf("log = %+v (%q)", log, log.Data)
	}

	stopped, err := client.CancelBackgroundTask(t.Context(), created.ID, dev.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stopped.Status != protocol.BackgroundTaskCancelled || stopped.CancelledBy != protocol.BackgroundTaskCancelledByUser || stopped.Outcome != protocol.BackgroundTaskOutcomeCancelled {
		t.Fatalf("stopped task = %+v", stopped)
	}
	if got, err := client.GetBackgroundTask(t.Context(), created.ID, dev.ID); err != nil || got.Status != protocol.BackgroundTaskCancelled {
		t.Fatalf("task after stopping = %+v, %v", got, err)
	}

	// The stopped task's outcome starts a turn; once it ends, the session
	// is busy only with the task still running.
	deadline = time.Now().Add(5 * time.Second)
	for {
		providers.mu.Lock()
		requests := providers.requests
		providers.mu.Unlock()
		snapshot, err := client.GetSessionSnapshot(t.Context(), created.ID)
		if err != nil {
			t.Fatal(err)
		}
		if requests >= 4 && snapshot.ActiveTurnID == "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("model calls = %d, active run %q", requests, snapshot.ActiveTurnID)
		}
		time.Sleep(10 * time.Millisecond)
	}
	// A deletion that doesn't confirm cancelling the running task is refused.
	running, err := client.QueryBackgroundTasks(t.Context(), protocol.BackgroundTaskQuery{SessionIDs: []string{created.ID}, State: "running"})
	if err != nil || len(running.Tasks) != 1 || running.Tasks[0].Key != "watch" {
		t.Fatalf("running tasks = %+v, %v", running, err)
	}
	if err := client.DeleteSession(t.Context(), created.ID, false); !hasAPIStatus(err, http.StatusConflict) {
		t.Fatalf("unconfirmed deletion = %v, want conflict", err)
	}
	if err := client.DeleteSession(t.Context(), created.ID, true); err != nil {
		t.Fatal(err)
	}
	if page, err := client.QueryBackgroundTasks(t.Context(), protocol.BackgroundTaskQuery{SessionIDs: []string{created.ID}}); err != nil || len(page.Tasks) != 0 {
		t.Fatalf("tasks after deletion = %+v, %v", page, err)
	}
}

func hasAPIStatus(err error, status int) bool {
	var apiErr *httpapi.APIError
	return errors.As(err, &apiErr) && apiErr.StatusCode == status
}
