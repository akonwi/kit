package daemonctl

import (
	"bufio"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/identifier"
)

// exerciseSessionProtocol runs a client against paths's running daemon over
// real HTTP: admission, mutation, snapshots, paged events and SSE, and
// direct bash work that another client attaches to watch.
func exerciseSessionProtocol(t *testing.T, ctx context.Context, paths apphome.Paths, workspace string) {
	t.Helper()
	client := attachedClient(t, ctx, paths)
	models, err := client.transport.ListModels(ctx)
	if err != nil || len(models.Models) == 0 {
		t.Fatalf("model catalog: %+v, %v", models, err)
	}
	created, err := client.transport.CreateSession(ctx, protocol.CreateSessionInput{CWD: workspace, Model: models.Models[0].ID, Name: "cross-release"})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	snapshot, err := client.transport.GetSessionSnapshot(ctx, created.ID)
	if err != nil || snapshot.Session.ID != created.ID {
		t.Fatalf("snapshot: %+v, %v", snapshot, err)
	}
	renamed, err := client.transport.RenameSession(ctx, created.ID, "cross-release-renamed")
	if err != nil || renamed.Name != "cross-release-renamed" {
		t.Fatalf("rename: %+v, %v", renamed, err)
	}
	batch, err := client.transport.GetSessionEvents(ctx, created.ID, snapshot.EventStreamID, snapshot.EventCursor)
	if err != nil || batch.ResyncRequired || len(batch.Events) != 1 || batch.Events[0].Kind() != protocol.SessionEventSessionNameChanged {
		t.Fatalf("event replay: %+v, %v", batch, err)
	}
	staleStream, err := identifier.New("stream_")
	if err != nil {
		t.Fatal(err)
	}
	resync, err := client.transport.GetSessionEvents(ctx, created.ID, staleStream, snapshot.EventCursor)
	if err != nil || !resync.ResyncRequired || resync.StreamID != snapshot.EventStreamID {
		t.Fatalf("resynchronization: %+v, %v", resync, err)
	}
	bashID, err := identifier.New("bash_")
	if err != nil {
		t.Fatal(err)
	}
	// Each client run in the shared workspace waits on its own marker.
	marker := filepath.Join(workspace, "release-active-"+bashID)
	quotedMarker := strings.ReplaceAll(marker, "'", "'\\''")
	command := "while [ ! -f '" + quotedMarker + "' ]; do sleep 0.05; done; printf protocol-ready"
	bash, err := client.transport.StartBash(ctx, created.ID, protocol.BashExecutionInput{ExecutionID: bashID, Command: command})
	if err != nil || bash.Status != protocol.BashExecutionRunning {
		t.Fatalf("start active work: %+v, %v", bash, err)
	}
	// Release the shell even when an assertion fails before the normal signal.
	defer func() { _ = os.WriteFile(marker, []byte("ready"), 0600) }()
	active, err := client.transport.GetSessionSnapshot(ctx, created.ID)
	if err != nil || active.ActiveBashExecutionID != bashID {
		t.Fatalf("active work snapshot: %+v, %v", active, err)
	}
	// Another client attaches while the work runs and sees it.
	observed, err := attachedClient(t, ctx, paths).transport.GetSessionSnapshot(ctx, created.ID)
	if err != nil || observed.ActiveBashExecutionID != bashID {
		t.Fatalf("attach during active work: %+v, %v", observed, err)
	}
	stream, err := client.transport.StreamSessionEvents(ctx, created.ID, snapshot.EventStreamID, snapshot.EventCursor)
	if err != nil {
		t.Fatalf("open SSE: %v", err)
	}
	defer stream.Close()
	reader := bufio.NewReader(stream)
	line, err := reader.ReadString('\n')
	if err != nil || !strings.HasPrefix(line, ":") {
		t.Fatalf("SSE greeting = %q, %v", line, err)
	}
	var gotEvent bool
	for i := 0; i < 12; i++ {
		line, err = reader.ReadString('\n')
		if err != nil {
			t.Fatalf("SSE replay: %v", err)
		}
		if strings.HasPrefix(line, "event: session.event") {
			gotEvent = true
			break
		}
	}
	if !gotEvent {
		t.Fatal("SSE did not replay a session event")
	}
	if err := os.WriteFile(marker, []byte("ready"), 0600); err != nil {
		t.Fatalf("release active shell: %v", err)
	}
	for bash.Status == protocol.BashExecutionRunning {
		bash, err = client.transport.GetBash(ctx, created.ID, bashID)
		if err != nil {
			t.Fatalf("read active work: %v", err)
		}
		time.Sleep(20 * time.Millisecond)
	}
	if bash.Status != protocol.BashExecutionCompleted || bash.Output != "protocol-ready" {
		t.Fatalf("active work outcome: %+v", bash)
	}
	settled, err := client.transport.GetSessionSnapshot(ctx, created.ID)
	if err != nil || len(settled.Messages) != 1 || settled.Messages[0].TurnID != "" || settled.Messages[0].BoundaryID != bashID || settled.Messages[0].BoundaryKind != "bash" {
		t.Fatalf("protocol-42 direct-bash context boundary: %+v, %v", settled, err)
	}
	history, err := client.transport.GetBashHistory(ctx, created.ID, 0, 10)
	if err != nil || len(history.Entries) != 1 || history.Entries[0].ID != bashID || history.Entries[0].Command != command || history.Entries[0].Status != string(protocol.BashExecutionCompleted) {
		t.Fatalf("protocol-42 bash history: %+v, %v", history, err)
	}
	listed, err := client.transport.ListSessions(ctx, workspace)
	if err != nil || len(listed) == 0 {
		t.Fatalf("list sessions: %+v, %v", listed, err)
	}
	if err := client.transport.DeleteSession(ctx, created.ID, false); err != nil {
		t.Fatalf("delete: %v", err)
	}
	_, err = client.transport.GetSessionSnapshot(ctx, created.ID)
	var apiErr *httpapi.APIError
	if !errors.As(err, &apiErr) || apiErr.StatusCode != 404 {
		t.Fatalf("deleted snapshot error = %v, want 404", err)
	}
}
