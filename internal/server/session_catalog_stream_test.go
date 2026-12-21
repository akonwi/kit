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
	notices := make(chan struct{})
	done := make(chan struct{})
	var readErr error
	go func() {
		defer close(done)
		readErr = httpapi.ReadStream(body, httpapi.StreamSessionCatalogEvents, func(_ httpapi.StreamRecord[protocol.SessionCatalogChanged]) error {
			select {
			case notices <- struct{}{}:
				return nil
			case <-ctx.Done():
				return ctx.Err()
			}
		})
	}()
	defer func() { cancel(); body.Close(); <-done }()
	wait := func(action string) {
		t.Helper()
		select {
		case <-notices:
		case <-done:
			t.Fatalf("%s: stream ended: %v", action, readErr)
		case <-ctx.Done():
			t.Fatalf("%s: no invalidation", action)
		}
	}
	wait("subscribe")
	id := createDeletionSession(t, writer, false)
	wait("create")
	if _, err := writer.RenameSession(ctx, id, "catalog test"); err != nil {
		t.Fatal(err)
	}
	wait("rename")
	if err := writer.DeleteSession(ctx, id, false); err != nil {
		t.Fatal(err)
	}
	wait("delete")
}
