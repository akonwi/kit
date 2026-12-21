package session_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

func TestCatalogChanges(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	destination := filepath.Join(root, "nested")
	if err := os.Mkdir(destination, 0o700); err != nil {
		t.Fatal(err)
	}
	ctx := t.Context()
	store, err := storage.Open(ctx, filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	createCtx, cancelCreate := context.WithCancel(ctx)
	defer cancelCreate()
	manager, err := session.NewManager(&catalogCreateStore{Store: store, cancelCreate: cancelCreate}, &authorityProviders{}, staticRuntimeBundleBuilder("system"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)

	changes := manager.SubscribeCatalog()
	secondSubscriber := manager.SubscribeCatalog()
	requireNext := func(subscription *session.CatalogSubscription, kind, id string) {
		t.Helper()
		wait, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		want := session.CatalogChange{Kind: kind, ID: id}
		if got, err := subscription.Next(wait); err != nil || got != want {
			t.Fatalf("Next() = %+v, %v; want %+v", got, err, want)
		}
	}
	refresh := func(kind, id, cwd string) []session.SessionRecord {
		t.Helper()
		requireNext(changes, kind, id)
		records, err := manager.List(ctx, cwd)
		if err != nil {
			t.Fatal(err)
		}
		return records
	}
	input := session.CreateInput{ID: "session_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", CWD: root, Model: "test/echo"}
	parent, err := manager.Create(ctx, input)
	if err != nil {
		t.Fatal(err)
	}
	requireNext(secondSubscriber, session.CatalogSessionCreated, parent.ID)
	if records := refresh(session.CatalogSessionCreated, parent.ID, ""); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("list after create = %+v", records)
	}
	if _, err := manager.Create(ctx, input); err != nil {
		t.Fatal(err)
	}
	temporary, err := manager.Create(ctx, session.CreateInput{CWD: root, Model: "test/echo", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Rename(ctx, parent.ID, ""); err == nil {
		t.Fatal("empty rename succeeded")
	}
	if _, err := manager.Rename(ctx, parent.ID, "Parent"); err != nil {
		t.Fatal(err)
	}
	if records := refresh(session.CatalogSessionUpdated, parent.ID, ""); len(records) != 1 || records[0].Name != "Parent" {
		t.Fatalf("list after rename = %+v", records)
	}

	// Preload the parent so droid initialization can't mask a missing fork or
	// activity signal.
	if _, err := manager.Snapshot(ctx, parent.ID); err != nil {
		t.Fatal(err)
	}
	requireNext(changes, session.CatalogSessionUpdated, parent.ID)
	fork, err := manager.Fork(ctx, parent.ID, session.ForkInput{})
	if err != nil {
		t.Fatal(err)
	}
	if records := refresh(session.CatalogSessionCreated, fork.Session.ID, ""); len(records) != 2 || records[0].ID != fork.Session.ID || records[0].ParentSessionName != "Parent" {
		t.Fatalf("list after fork = %+v", records)
	}
	if _, err := manager.Rename(ctx, parent.ID, "New parent"); err != nil {
		t.Fatal(err)
	}
	requireNext(changes, session.CatalogSessionUpdated, parent.ID)
	requireNext(changes, session.CatalogSessionUpdated, fork.Session.ID)
	if record, err := manager.CatalogRecord(ctx, fork.Session.ID); err != nil || record.ParentSessionName != "New parent" {
		t.Fatalf("child catalog record = %+v, %v", record, err)
	}
	if _, err := manager.CatalogRecord(ctx, temporary.ID); !errors.Is(err, session.ErrNotFound) {
		t.Fatalf("temporary catalog record = %v, want ErrNotFound", err)
	}
	if _, err := manager.RunPrompt(ctx, parent.ID, "move to the top"); err != nil {
		t.Fatal(err)
	}
	if records := refresh(session.CatalogSessionUpdated, parent.ID, ""); len(records) != 2 || records[0].ID != parent.ID {
		t.Fatalf("list after activity = %+v", records)
	}

	const mutation = "catalog-test-cwd"
	if _, err := manager.ChangeCWDWithID(ctx, parent.ID, mutation, destination); err != nil {
		t.Fatal(err)
	}
	if records := refresh(session.CatalogSessionUpdated, parent.ID, destination); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("destination list after cwd change = %+v", records)
	}
	if _, err := manager.ChangeCWDWithID(ctx, parent.ID, mutation, destination); err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(ctx, fork.Session.ID); err != nil {
		t.Fatal(err)
	}
	if records := refresh(session.CatalogSessionDeleted, fork.Session.ID, ""); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("list after deletion = %+v", records)
	}
	if _, err := manager.Create(createCtx, session.CreateInput{ID: canceledCreateID, CWD: root, Model: "test/echo"}); !errors.Is(err, context.Canceled) {
		t.Fatalf("create with canceled readback = %v, want context.Canceled", err)
	}
	if records := refresh(session.CatalogResync, "", root); len(records) != 1 || records[0].ID != canceledCreateID {
		t.Fatalf("list after create with canceled readback = %+v", records)
	}
	// The preceding ordinary delete had no children, so the next event was
	// the canceled create's resync. Delete a parent to cover the other path.
	child, err := manager.Fork(ctx, parent.ID, session.ForkInput{})
	if err != nil {
		t.Fatal(err)
	}
	requireNext(changes, session.CatalogSessionCreated, child.Session.ID)
	if err := manager.Delete(ctx, parent.ID); err != nil {
		t.Fatal(err)
	}
	requireNext(changes, session.CatalogSessionDeleted, parent.ID)
	requireNext(changes, session.CatalogResync, "")
	if row, err := manager.CatalogRecord(ctx, child.Session.ID); err != nil || row.ParentSessionID != "" || row.ParentSessionName != "" {
		t.Fatalf("detached child catalog record = %+v, %v", row, err)
	}
	if err := manager.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := changes.Next(ctx); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("Next after shutdown = %v, want ErrClosed", err)
	}
	if _, err := manager.SubscribeCatalog().Next(ctx); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("new subscription Next after shutdown = %v, want ErrClosed", err)
	}
}

const canceledCreateID = "session_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

type catalogCreateStore struct {
	*storage.Store
	cancelCreate context.CancelFunc
}

func (s *catalogCreateStore) CreateSession(ctx context.Context, input session.NewSession) (session.SessionRecord, error) {
	record, err := s.Store.CreateSession(ctx, input)
	if err == nil && input.ID == canceledCreateID {
		s.cancelCreate()
		return session.SessionRecord{}, ctx.Err()
	}
	return record, err
}
