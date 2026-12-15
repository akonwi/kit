package session_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

func deletionTestManager(t *testing.T) (*session.Manager, *storage.Store, string) {
	t.Helper()
	root := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	droids := filepath.Join(root, "droids")
	manager, err := session.NewManager(store, &authorityProviders{}, staticRuntimeBundleBuilder("system"), session.WithDroidStoreDirectory(droids))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	return manager, store, droids
}

func nextDeletion(t *testing.T, subscription *session.DeletionSubscription) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	id, err := subscription.Next(ctx)
	if err != nil {
		t.Fatalf("Next() = %v", err)
	}
	return id
}

func createPersisted(t *testing.T, manager *session.Manager, parent string) string {
	t.Helper()
	record, err := manager.Create(t.Context(), session.CreateInput{CWD: t.TempDir(), Model: "test/echo", ParentSessionID: parent})
	if err != nil {
		t.Fatal(err)
	}
	return record.ID
}

func TestDeletionSubscribersHearEachRemovedSessionOnce(t *testing.T) {
	manager, _, _ := deletionTestManager(t)
	first, err := manager.SubscribeDeletions()
	if err != nil {
		t.Fatal(err)
	}
	second, err := manager.SubscribeDeletions()
	if err != nil {
		t.Fatal(err)
	}
	deleted := createPersisted(t, manager, "")
	parent := createPersisted(t, manager, "")
	leaf := createPersisted(t, manager, parent)
	unrelated := createPersisted(t, manager, "")
	sentinel := createPersisted(t, manager, "")
	temporary, err := manager.Create(t.Context(), session.CreateInput{CWD: t.TempDir(), Model: "test/echo", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}

	if err := manager.Delete(t.Context(), deleted); err != nil {
		t.Fatal(err)
	}
	if err := manager.DeleteLeaf(t.Context(), parent); !errors.Is(err, session.ErrSessionHasChildren) {
		t.Fatalf("DeleteLeaf(parent with child) = %v", err)
	}
	if err := manager.DeleteLeaf(t.Context(), leaf); err != nil {
		t.Fatal(err)
	}
	// None of these removes a row, so none is announced.
	if err := manager.Delete(t.Context(), deleted); err != nil {
		t.Fatalf("repeated Delete() = %v", err)
	}
	if err := manager.Delete(t.Context(), "session_"+strings.Repeat("0", 32)); !errors.Is(err, session.ErrNotFound) {
		t.Fatalf("Delete(unknown) = %v", err)
	}
	if err := manager.Delete(t.Context(), "not-a-session"); !errors.Is(err, session.ErrInvalidInput) {
		t.Fatalf("Delete(invalid) = %v", err)
	}
	if err := manager.Delete(t.Context(), temporary.ID); !errors.Is(err, session.ErrTemporary) {
		t.Fatalf("Delete(temporary) = %v", err)
	}
	if err := manager.DisposeTemporary(t.Context(), temporary.ID); err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(t.Context(), sentinel); err != nil {
		t.Fatal(err)
	}

	want := []string{deleted, leaf, sentinel}
	for name, subscription := range map[string]*session.DeletionSubscription{"first": first, "second": second} {
		got := []string{nextDeletion(t, subscription), nextDeletion(t, subscription), nextDeletion(t, subscription)}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("%s subscriber heard %v, want %v", name, got, want)
		}
	}
	if _, err := manager.Get(t.Context(), unrelated); err != nil {
		t.Fatalf("unrelated session after deletions: %v", err)
	}
}

func TestDeletionSubscriptionStartsAtTheNextDeletion(t *testing.T) {
	manager, _, _ := deletionTestManager(t)
	earlier := createPersisted(t, manager, "")
	later := createPersisted(t, manager, "")
	if err := manager.Delete(t.Context(), earlier); err != nil {
		t.Fatal(err)
	}
	subscription, err := manager.SubscribeDeletions()
	if err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(t.Context(), later); err != nil {
		t.Fatal(err)
	}
	if got := nextDeletion(t, subscription); got != later {
		t.Fatalf("first deletion heard = %q, want %q", got, later)
	}
}

func TestDeletionIsAnnouncedWhenCleanupFailsAfterCommit(t *testing.T) {
	manager, _, droids := deletionTestManager(t)
	subscription, err := manager.SubscribeDeletions()
	if err != nil {
		t.Fatal(err)
	}
	id := createPersisted(t, manager, "")
	// A non-empty directory where the droid store belongs can't be removed,
	// so cleanup fails after the registry row is gone.
	blocked := filepath.Join(droids, id+".db")
	if err := os.MkdirAll(filepath.Join(blocked, "child"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(t.Context(), id); err == nil {
		t.Fatal("Delete() with blocked cleanup succeeded")
	}
	if _, err := manager.Get(t.Context(), id); !errors.Is(err, session.ErrNotFound) {
		t.Fatalf("Get() after committed deletion = %v", err)
	}
	if got := nextDeletion(t, subscription); got != id {
		t.Fatalf("deletion heard = %q, want %q", got, id)
	}
	// The retry completes cleanup without announcing the session again.
	if err := os.RemoveAll(blocked); err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(t.Context(), id); err != nil {
		t.Fatalf("retried Delete() = %v", err)
	}
	sentinel := createPersisted(t, manager, "")
	if err := manager.Delete(t.Context(), sentinel); err != nil {
		t.Fatal(err)
	}
	if got := nextDeletion(t, subscription); got != sentinel {
		t.Fatalf("deletion after retry = %q, want %q", got, sentinel)
	}
}

func TestDeletedSessionsProvesOnlyDeletions(t *testing.T) {
	manager, store, _ := deletionTestManager(t)
	deleted := createPersisted(t, manager, "")
	live := createPersisted(t, manager, "")
	archived := createPersisted(t, manager, "")
	temporary, err := manager.Create(t.Context(), session.CreateInput{CWD: t.TempDir(), Model: "test/echo", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}
	disposed, err := manager.Create(t.Context(), session.CreateInput{CWD: t.TempDir(), Model: "test/echo", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}
	if err := manager.Delete(t.Context(), deleted); err != nil {
		t.Fatal(err)
	}
	if err := store.ArchiveSession(t.Context(), archived, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := manager.DisposeTemporary(t.Context(), disposed.ID); err != nil {
		t.Fatal(err)
	}
	unknown := "session_" + strings.Repeat("f", 32)
	got, err := manager.DeletedSessions(t.Context(), []string{live, deleted, archived, temporary.ID, disposed.ID, unknown, deleted})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{deleted}; !reflect.DeepEqual(got, want) {
		t.Fatalf("DeletedSessions() = %v, want %v", got, want)
	}
	if _, err := manager.DeletedSessions(t.Context(), []string{"not-a-session"}); !errors.Is(err, session.ErrInvalidInput) {
		t.Fatalf("DeletedSessions(invalid) = %v", err)
	}
	tooMany := make([]string, session.MaxDeletionLookup+1)
	for index := range tooMany {
		tooMany[index] = live
	}
	if _, err := manager.DeletedSessions(t.Context(), tooMany); !errors.Is(err, session.ErrInvalidInput) {
		t.Fatalf("DeletedSessions(too many) = %v", err)
	}
}

func TestDeletionSubscriptionsEndAfterShutdown(t *testing.T) {
	manager, _, _ := deletionTestManager(t)
	subscription, err := manager.SubscribeDeletions()
	if err != nil {
		t.Fatal(err)
	}
	id := createPersisted(t, manager, "")
	if err := manager.Delete(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	manager.Close()
	// A deletion committed before shutdown is still read, then the end.
	if got := nextDeletion(t, subscription); got != id {
		t.Fatalf("deletion heard = %q, want %q", got, id)
	}
	if _, err := subscription.Next(t.Context()); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("Next() after shutdown = %v, want ErrClosed", err)
	}
	if _, err := manager.SubscribeDeletions(); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("SubscribeDeletions() after shutdown = %v, want ErrClosed", err)
	}
}
