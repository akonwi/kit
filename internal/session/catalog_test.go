package session_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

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

	changes := manager.CatalogChanges()
	requireOpen := func(channel <-chan struct{}, operation string) {
		t.Helper()
		if channel == nil {
			t.Fatalf("%s: nil catalog channel", operation)
		}
		select {
		case <-channel:
			t.Fatalf("%s: unexpected invalidation", operation)
		default:
		}
	}
	requireClosed := func(channel <-chan struct{}, operation string) {
		t.Helper()
		select {
		case <-channel:
		default:
			t.Fatalf("%s: catalog channel did not close", operation)
		}
	}
	refresh := func(operation, cwd string) []session.SessionRecord {
		t.Helper()
		requireClosed(changes, operation)
		changes = manager.CatalogChanges()
		requireOpen(changes, operation)
		records, err := manager.List(ctx, cwd)
		if err != nil {
			t.Fatal(err)
		}
		return records
	}
	requireOpen(changes, "initial subscription")
	secondSubscriber := manager.CatalogChanges()
	input := session.CreateInput{ID: "session_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", CWD: root, Model: "test/echo"}
	parent, err := manager.Create(ctx, input)
	if err != nil {
		t.Fatal(err)
	}
	requireClosed(secondSubscriber, "create (second subscriber)")
	if records := refresh("create", ""); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("list after create = %+v", records)
	}
	if _, err := manager.Create(ctx, input); err != nil {
		t.Fatal(err)
	}
	requireOpen(changes, "create replay")
	if _, err := manager.Create(ctx, session.CreateInput{CWD: root, Model: "test/echo", Temporary: true}); err != nil {
		t.Fatal(err)
	}
	requireOpen(changes, "temporary create")
	if _, err := manager.Rename(ctx, parent.ID, ""); err == nil {
		t.Fatal("empty rename succeeded")
	}
	requireOpen(changes, "rejected rename")
	if _, err := manager.Rename(ctx, parent.ID, "Parent"); err != nil {
		t.Fatal(err)
	}
	if records := refresh("rename", ""); len(records) != 1 || records[0].Name != "Parent" {
		t.Fatalf("list after rename = %+v", records)
	}

	// Preload the parent so droid initialization can't mask a missing fork or
	// activity signal.
	if _, err := manager.Snapshot(ctx, parent.ID); err != nil {
		t.Fatal(err)
	}
	changes = manager.CatalogChanges()
	fork, err := manager.Fork(ctx, parent.ID, session.ForkInput{})
	if err != nil {
		t.Fatal(err)
	}
	if records := refresh("fork", ""); len(records) != 2 || records[0].ID != fork.Session.ID || records[0].ParentSessionName != "Parent" {
		t.Fatalf("list after fork = %+v", records)
	}
	if _, err := manager.RunPrompt(ctx, parent.ID, "move to the top"); err != nil {
		t.Fatal(err)
	}
	if records := refresh("activity", ""); len(records) != 2 || records[0].ID != parent.ID {
		t.Fatalf("list after activity = %+v", records)
	}

	const mutation = "catalog-test-cwd"
	if _, err := manager.ChangeCWDWithID(ctx, parent.ID, mutation, destination); err != nil {
		t.Fatal(err)
	}
	if records := refresh("cwd", destination); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("destination list after cwd change = %+v", records)
	}
	if _, err := manager.ChangeCWDWithID(ctx, parent.ID, mutation, destination); err != nil {
		t.Fatal(err)
	}
	requireOpen(changes, "cwd replay")
	if err := manager.DeleteLeaf(ctx, fork.Session.ID); err != nil {
		t.Fatal(err)
	}
	if records := refresh("delete", ""); len(records) != 1 || records[0].ID != parent.ID {
		t.Fatalf("list after deletion = %+v", records)
	}
	if _, err := manager.Create(createCtx, session.CreateInput{ID: canceledCreateID, CWD: root, Model: "test/echo"}); !errors.Is(err, context.Canceled) {
		t.Fatalf("create with canceled readback = %v, want context.Canceled", err)
	}
	if records := refresh("create with canceled readback", root); len(records) != 1 || records[0].ID != canceledCreateID {
		t.Fatalf("list after create with canceled readback = %+v", records)
	}
	if err := manager.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	requireClosed(changes, "shutdown")
	if got := manager.CatalogChanges(); got != nil {
		t.Fatal("CatalogChanges after shutdown did not return nil")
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
