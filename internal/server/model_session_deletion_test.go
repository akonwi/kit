package server

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
)

// deletionProviders calls delete_session once with deleteArguments when it is
// set, and records the tool's result.
type deletionProviders struct {
	daemonEchoProviders
	mu              sync.Mutex
	deleteArguments string
	// toolName is the tool the model calls; delete_session when empty.
	toolName string
	result   string
}

func (p *deletionProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, fmt.Errorf("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}

func (p *deletionProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	response := droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: "done"}}}
	if len(request.Tools) == 0 {
		return &daemonEchoStream{final: response}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, message := range request.Messages {
		if result, ok := message.(droids.ToolResultMessage); ok && result.ProviderCallID == "delete_call" {
			for _, part := range result.Content {
				if text, ok := part.(droids.TextContent); ok {
					p.result = text.Text
				}
			}
		}
	}
	if p.deleteArguments != "" {
		name := p.toolName
		if name == "" {
			name = "delete_session"
		}
		response.StopReason = droids.StopReasonToolUse
		response.Content = []droids.AssistantContent{droids.ToolCall{ID: "delete_call", Name: name, Arguments: json.RawMessage(p.deleteArguments)}}
		p.deleteArguments = ""
	}
	return &daemonEchoStream{final: response}
}

func TestModelDeletesItsChildSessionsAfterTheUserApproves(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	providers := &deletionProviders{}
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
		case <-time.After(10 * time.Second):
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
	cwd := t.TempDir()
	owner, err := client.CreateSession(t.Context(), protocol.CreateSessionInput{CWD: cwd, Name: "Coordinator", Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.Prompt(t.Context(), owner.ID, "hello"); err != nil {
		t.Fatal(err)
	}
	child, err := client.ForkSession(t.Context(), owner.ID, protocol.ForkSessionInput{Name: "Docs"})
	if err != nil {
		t.Fatal(err)
	}
	grandchild, err := client.ForkSession(t.Context(), child.Session.ID, protocol.ForkSessionInput{Name: "Docs fork"})
	if err != nil {
		t.Fatal(err)
	}
	sibling, err := client.ForkSession(t.Context(), owner.ID, protocol.ForkSessionInput{Name: "API"})
	if err != nil {
		t.Fatal(err)
	}

	// Another client hears of each deleted session without watching it.
	observer := localTransport(paths)
	defer observer.CloseIdleConnections()
	heard := watchServerEvents(t, observer)

	providers.mu.Lock()
	providers.deleteArguments = `{"sessionIds":["` + child.Session.ID + `"]}`
	providers.mu.Unlock()
	reservation, err := client.StartPrompt(t.Context(), owner.ID, "delete the docs session")
	if err != nil {
		t.Fatal(err)
	}
	var pending protocol.InteractionRequest
	deadline = time.Now().Add(5 * time.Second)
	for {
		snapshot, err := client.GetSessionSnapshot(t.Context(), owner.ID)
		if err != nil {
			t.Fatal(err)
		}
		if len(snapshot.PendingInteractions) == 1 {
			pending = snapshot.PendingInteractions[0]
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the deletion never asked for approval")
		}
		time.Sleep(10 * time.Millisecond)
	}
	wantDetail := "Docs · " + cwd + " · active just now\n↳ Docs fork · " + cwd + " · active just now\n\nThis can’t be undone."
	if pending.Kind != protocol.InteractionConfirm || pending.Title != "Delete 2 sessions?" || pending.Detail != wantDetail ||
		pending.ConfirmLabel != "Delete" || pending.CancelLabel != "Keep" || pending.TurnID != reservation.TurnID || pending.ToolCallID == "" {
		t.Fatalf("approval = %#v", pending)
	}
	confirmed := true
	if err := client.RespondInteraction(t.Context(), owner.ID, protocol.InteractionResponse{RequestID: pending.ID, Confirmed: &confirmed}); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(5 * time.Second)
	for {
		turn, err := client.GetTurn(t.Context(), owner.ID, reservation.TurnID)
		if err != nil {
			t.Fatal(err)
		}
		if turn.Status == protocol.TurnStatusCompleted {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("turn = %#v", turn)
		}
		time.Sleep(10 * time.Millisecond)
	}

	providers.mu.Lock()
	result := providers.result
	providers.mu.Unlock()
	want := fmt.Sprintf(`{"deleted":[{"id":%q,"name":"Docs fork"},{"id":%q,"name":"Docs"}],"resolution":"answered","message":"Deleted 2 sessions."}`, grandchild.Session.ID, child.Session.ID)
	if result != want {
		t.Fatalf("tool result = %s\nwant %s", result, want)
	}
	if got := []string{nextServerDeletion(t, heard), nextServerDeletion(t, heard)}; !slices.Equal(got, []string{grandchild.Session.ID, child.Session.ID}) {
		t.Fatalf("deletions heard = %v, want the grandchild then the child", got)
	}
	sessions, err := client.ListSessions(t.Context(), "")
	if err != nil {
		t.Fatal(err)
	}
	var remaining []string
	for _, session := range sessions {
		remaining = append(remaining, session.ID)
	}
	expected := []string{owner.ID, sibling.Session.ID}
	slices.Sort(remaining)
	slices.Sort(expected)
	if !slices.Equal(remaining, expected) {
		t.Fatalf("remaining sessions = %v", remaining)
	}
}

// startDeletionDaemon runs a daemon on paths until the returned stop is
// called.
func startDeletionDaemon(t *testing.T, paths apphome.Paths, providers *deletionProviders) (client *clienttransport.Client, stop func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, RunOptions{Paths: paths, Providers: providers, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	}()
	client = localTransport(paths)
	stop = func() {
		client.CloseIdleConnections()
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(10 * time.Second):
			t.Error("daemon shutdown blocked")
		}
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, _, err := client.Probe(t.Context(), true); err == nil {
			return client, stop
		}
		if time.Now().After(deadline) {
			stop()
			t.Fatal("daemon not ready")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestADeletionApprovalSurvivesARestartAndChecksOwnershipAgain(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	providers := &deletionProviders{}
	client, stop := startDeletionDaemon(t, paths, providers)
	cwd := t.TempDir()
	owner, err := client.CreateSession(t.Context(), protocol.CreateSessionInput{CWD: cwd, Name: "Coordinator", Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.Prompt(t.Context(), owner.ID, "hello"); err != nil {
		t.Fatal(err)
	}
	docs, err := client.ForkSession(t.Context(), owner.ID, protocol.ForkSessionInput{Name: "Docs"})
	if err != nil {
		t.Fatal(err)
	}
	api, err := client.ForkSession(t.Context(), owner.ID, protocol.ForkSessionInput{Name: "API"})
	if err != nil {
		t.Fatal(err)
	}
	providers.mu.Lock()
	providers.deleteArguments = `{"sessionIds":["` + docs.Session.ID + `","` + api.Session.ID + `"]}`
	providers.mu.Unlock()
	reservation, err := client.StartPrompt(t.Context(), owner.ID, "delete both")
	if err != nil {
		t.Fatal(err)
	}
	asked := waitForApproval(t, client, owner.ID)
	if asked.Title != "Delete 2 sessions?" {
		t.Fatalf("approval = %#v", asked)
	}
	stop()

	client, stop = startDeletionDaemon(t, paths, providers)
	defer stop()
	// While the daemon was down, the user deleted the API session.
	if err := client.DeleteSession(t.Context(), api.Session.ID, false); err != nil {
		t.Fatal(err)
	}
	pending := waitForApproval(t, client, owner.ID)
	if pending.ID != asked.ID || pending.TurnID != reservation.TurnID {
		t.Fatalf("after restart: approval = %#v, want %s on turn %s", pending, asked.ID, reservation.TurnID)
	}
	confirmed := true
	if err := client.RespondInteraction(t.Context(), owner.ID, protocol.InteractionResponse{RequestID: pending.ID, Confirmed: &confirmed}); err != nil {
		t.Fatal(err)
	}
	waitForTurnStatus(t, client, owner.ID, reservation.TurnID, protocol.TurnStatusCompleted)
	providers.mu.Lock()
	result := providers.result
	providers.mu.Unlock()
	want := fmt.Sprintf(`{"deleted":[{"id":%q,"name":"Docs"}],"failed":[{"id":%q,"error":"this session has no child with this ID"}],"resolution":"answered","message":"Deleted 1 session; 1 not deleted."}`, docs.Session.ID, api.Session.ID)
	if result != want {
		t.Fatalf("tool result = %s\nwant %s", result, want)
	}
}

func waitForApproval(t *testing.T, client *clienttransport.Client, sessionID string) protocol.InteractionRequest {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		snapshot, err := client.GetSessionSnapshot(t.Context(), sessionID)
		if err != nil {
			t.Fatal(err)
		}
		if len(snapshot.PendingInteractions) == 1 {
			return snapshot.PendingInteractions[0]
		}
		if time.Now().After(deadline) {
			t.Fatalf("pending interactions = %#v", snapshot.PendingInteractions)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func waitForTurnStatus(t *testing.T, client *clienttransport.Client, sessionID, turnID string, status protocol.TurnStatus) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		turn, err := client.GetTurn(t.Context(), sessionID, turnID)
		if err != nil {
			t.Fatal(err)
		}
		if turn.Status == status {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("turn = %#v", turn)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestAModelQuestionAnsweredAfterARestartFinishesItsTurn(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	providers := &deletionProviders{}
	client, stop := startDeletionDaemon(t, paths, providers)
	owner, err := client.CreateSession(t.Context(), protocol.CreateSessionInput{CWD: t.TempDir(), Name: "Questions", Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	providers.mu.Lock()
	providers.toolName, providers.deleteArguments = "confirm_from_user", `{"title":"Proceed?"}`
	providers.mu.Unlock()
	reservation, err := client.StartPrompt(t.Context(), owner.ID, "ask me")
	if err != nil {
		t.Fatal(err)
	}
	asked := waitForApproval(t, client, owner.ID)
	stop()

	client, stop = startDeletionDaemon(t, paths, providers)
	defer stop()
	pending := waitForApproval(t, client, owner.ID)
	if pending.ID != asked.ID {
		t.Fatalf("after restart: %#v, want %s", pending, asked.ID)
	}
	confirmed := true
	if err := client.RespondInteraction(t.Context(), owner.ID, protocol.InteractionResponse{RequestID: pending.ID, Confirmed: &confirmed}); err != nil {
		t.Fatal(err)
	}
	waitForTurnStatus(t, client, owner.ID, reservation.TurnID, protocol.TurnStatusCompleted)
	providers.mu.Lock()
	result := providers.result
	providers.mu.Unlock()
	if result != `{"confirmed":true}` {
		t.Fatalf("tool result = %s", result)
	}
}
