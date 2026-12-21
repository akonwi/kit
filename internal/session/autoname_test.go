package session_test

import (
	"context"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

func TestAutomaticNamingUsesPrivateForkAndPreservesExplicitNames(t *testing.T) {
	t.Parallel()

	root := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers := &authorityProviders{}
	renameStarted, allowRename := make(chan struct{}), make(chan struct{})
	manager, err := session.NewManager(
		&gatedAutoNameStore{Store: store, started: renameStarted, proceed: allowRename}, providers, staticRuntimeBundleBuilder("system"),
		session.WithDroidStoreDirectory(filepath.Join(root, "droids")),
		session.WithAutomaticNaming(),
	)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)

	unnamed, err := manager.Create(t.Context(), session.CreateInput{CWD: root, Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.RunPrompt(t.Context(), unnamed.ID, "inspect the parser"); err != nil {
		t.Fatal(err)
	}
	if got, err := manager.Get(t.Context(), unnamed.ID); err != nil || got.Name != "" {
		t.Fatalf("name after one turn = %q, %v", got.Name, err)
	}
	if _, err := manager.RunPrompt(t.Context(), unnamed.ID, "then add a test"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-renameStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("automatic rename did not start")
	}
	changes := manager.SubscribeCatalog()
	close(allowRename)
	wait, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	want := session.CatalogChange{Kind: session.CatalogSessionUpdated, ID: unnamed.ID}
	if got, err := changes.Next(wait); err != nil || got != want {
		t.Fatalf("automatic rename notification = %+v, %v; want %+v", got, err, want)
	}
	named, err := manager.Get(t.Context(), unnamed.ID)
	if err != nil {
		t.Fatal(err)
	}
	if named.Name != "reply 3" {
		t.Fatalf("automatic name = %q, want reply 3", named.Name)
	}
	providers.mu.Lock()
	titleRequest := providers.requests[len(providers.requests)-1]
	providers.mu.Unlock()
	if !strings.Contains(titleRequest.SystemPrompt, "conversation titles") || len(titleRequest.Tools) != 0 {
		t.Fatalf("title request prompt = %q tools = %d", titleRequest.SystemPrompt, len(titleRequest.Tools))
	}

	explicit, err := manager.Create(t.Context(), session.CreateInput{CWD: root, Name: "Keep this", Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	providers.mu.Lock()
	before := providers.calls
	providers.mu.Unlock()
	if _, err := manager.RunPrompt(t.Context(), explicit.ID, "first"); err != nil {
		t.Fatal(err)
	}
	if _, err := manager.RunPrompt(t.Context(), explicit.ID, "second"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		providers.mu.Lock()
		calls := providers.calls
		providers.mu.Unlock()
		if calls >= before+3 || time.Now().After(deadline) {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	got, err := manager.Get(t.Context(), explicit.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.Name != "Keep this" {
		t.Fatalf("explicit name = %q", got.Name)
	}
}

// Gate the first rename so the test can sample the catalog after the prompt's
// activity signal but before the background auto-name write.
type gatedAutoNameStore struct {
	*storage.Store
	started     chan<- struct{}
	startedOnce sync.Once
	proceed     <-chan struct{}
}

func (s *gatedAutoNameStore) RenameSession(ctx context.Context, id, name string) (session.SessionRecord, error) {
	s.startedOnce.Do(func() { close(s.started) })
	select {
	case <-s.proceed:
	case <-ctx.Done():
		return session.SessionRecord{}, ctx.Err()
	}
	return s.Store.RenameSession(ctx, id, name)
}
