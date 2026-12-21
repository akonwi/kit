package server

import (
	"context"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

func TestSessionCatalogStream(t *testing.T) {
	paths := deletionDaemon(t)
	listener, writer := deletionClient(t, paths), deletionClient(t, paths)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	body, err := httpapi.OpenStream(ctx, listener, httpapi.StreamSessionCatalogEvents, httpapi.ServerPath{})
	if err != nil {
		t.Fatal(err)
	}
	notices := make(chan protocol.SessionCatalogEvent)
	done := make(chan struct{})
	var readErr error
	go func() {
		defer close(done)
		readErr = httpapi.ReadStream(body, httpapi.StreamSessionCatalogEvents, func(record httpapi.StreamRecord[protocol.SessionCatalogEvent]) error {
			select {
			case notices <- record.Payload:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
	}()
	defer func() { cancel(); body.Close(); <-done }()
	wait := func(action string) protocol.SessionCatalogEvent {
		t.Helper()
		select {
		case notice := <-notices:
			if notice.Kind != action {
				t.Fatalf("received %s, want %s", notice.Kind, action)
			}
			return notice
		case <-done:
			t.Fatalf("%s: stream ended: %v", action, readErr)
		case <-ctx.Done():
			t.Fatalf("%s: no event", action)
		}
		return protocol.SessionCatalogEvent{}
	}
	wait("session.catalog.changed")
	id := createDeletionSession(t, writer, false)
	if got := wait("session.created").Session; got == nil || got.ID != id || got.CWD == "" {
		t.Fatal("create did not include a usable session summary")
	}
	if _, err := writer.RenameSession(ctx, id, "catalog test"); err != nil {
		t.Fatal(err)
	}
	if got := wait("session.updated").Session; got == nil || got.ID != id || got.Name != "catalog test" {
		t.Fatal("rename did not include updated summary")
	}
	if err := writer.DeleteSession(ctx, id, false); err != nil {
		t.Fatal(err)
	}
	if got := wait("session.deleted"); got.SessionID != id || got.Session != nil {
		t.Fatal("delete did not identify the removed session")
	}
	// An ordinary deletion should not force another list read.
	next := createDeletionSession(t, writer, false)
	if got := wait("session.created").Session; got == nil || got.ID != next {
		t.Fatal("missing creation after deletion")
	}
}
