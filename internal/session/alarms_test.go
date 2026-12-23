package session_test

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/alarm"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

func TestSessionAlarmWakesUnloadedSessionAsContext(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	base := t.TempDir()
	store, err := storage.Open(ctx, filepath.Join(base, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers := &authorityProviders{block: make(chan struct{}), started: make(chan struct{})}
	var manager *session.Manager
	ready := make(chan struct{})
	delivered := make(chan error, 1)
	scheduler, err := alarm.Open(ctx, alarm.Options{Path: filepath.Join(base, "alarms.sqlite"), WithDroid: func(ctx context.Context, id droids.ConversationID, deliver func(*droids.Droid) error) error {
		select {
		case <-ready:
		case <-ctx.Done():
			return ctx.Err()
		}
		err := manager.WithAlarmDroid(ctx, id, deliver)
		select {
		case delivered <- err:
		default:
		}
		return err
	}})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		closeCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := scheduler.Close(closeCtx); err != nil {
			t.Error(err)
		}
	}()
	manager, err = session.NewManager(store, providers, staticRuntimeBundleBuilder("system"), session.WithDroidStoreDirectory(filepath.Join(base, "droids")), session.WithAlarmTools(scheduler.Tools()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	close(ready)
	record, err := manager.Create(ctx, session.CreateInput{CWD: base, Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	a, err := scheduler.Schedule(ctx, droids.ConversationID(record.ID), time.Now(), 0, "check the report")
	if err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-delivered:
		if err != nil {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	select {
	case <-providers.started:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	wantID := fmt.Sprintf("%s:%d", a.ID, a.At.UnixMilli())
	for {
		snap, err := manager.Snapshot(ctx, record.ID)
		if err != nil {
			t.Fatal(err)
		}
		if snap.ActiveRunID != "" {
			page, err := manager.Events(ctx, record.ID, snap.EventStreamID, 0)
			if err != nil {
				t.Fatal(err)
			}
			if page.ResyncRequired {
				t.Fatal("alarm turn event stream requires resync")
			}
			if !slices.ContainsFunc(page.Events, func(e session.Event) bool { return e.Kind == session.EventBoundaryCreated && e.BoundaryID == wantID }) {
				t.Fatalf("alarm event missing: %+v", page.Events)
			}
			if slices.ContainsFunc(page.Events, func(e session.Event) bool { return e.Kind == session.EventUserMessage }) {
				t.Fatal("alarm emitted a user message")
			}
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-ticker.C:
		}
	}
	providers.mu.Lock()
	request := providers.requests[0]
	providers.mu.Unlock()
	if !slices.ContainsFunc(request.Tools, func(tool droids.ToolSchema) bool { return tool.Name == "set_alarm" }) {
		t.Fatal("persistent session missing alarm tool")
	}
	close(providers.block)
	for {
		snap, err := manager.Snapshot(ctx, record.ID)
		if err != nil {
			t.Fatal(err)
		}
		if snap.ActiveRunID == "" {
			if !slices.ContainsFunc(snap.Messages, func(m session.TranscriptMessage) bool {
				return m.Role == "context" && m.BoundaryID == wantID && m.BoundaryKind == "alarm"
			}) {
				t.Fatalf("settled alarm context missing: %+v", snap.Messages)
			}
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-ticker.C:
		}
	}
}
