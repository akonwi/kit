package session_test

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

// Sessions on a Codex model the catalog no longer lists keep opening, report
// the thinking level they will use, and can switch away, but cannot switch to
// another unlisted model.
func TestUnlistedCodexModelSessionsOpenAndSwitchAway(t *testing.T) {
	base := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(base, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers, err := droids.NewProviders(droids.OpenAICodex{Credentials: droids.OpenAICodexCredentials{
		AccessToken: "access-token", AccountID: "account-1", ExpiresAt: time.Now().Add(time.Hour),
	}})
	if err != nil {
		t.Fatal(err)
	}
	const id = "session_cccccccccccccccccccccccccccccccc"
	if _, err := store.CreateSession(t.Context(), session.NewSession{
		ID: id, ScratchpadOwnerID: id, CWD: base, Persistent: true,
		ModelProvider: "openai-codex", ModelID: "gpt-5.6-sol", ThinkingLevel: "minimal",
	}); err != nil {
		t.Fatal(err)
	}
	manager, err := session.NewManager(store, providers, staticRuntimeBundleBuilder("system"), session.WithDroidStoreDirectory(filepath.Join(base, "droids")))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)

	snapshot, err := manager.Snapshot(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	got := snapshot.Session
	if got.ModelProvider != "openai-codex" || got.ModelID != "gpt-5.6-sol" || got.ThinkingLevel != "low" || got.ConfigurationRevision != 2 {
		t.Fatalf("opened session = %s/%s %q revision %d", got.ModelProvider, got.ModelID, got.ThinkingLevel, got.ConfigurationRevision)
	}
	if want := `Thinking level "minimal" is unavailable for openai-codex/gpt-5.6-sol; using "low".`; len(snapshot.Warnings) != 1 || snapshot.Warnings[0] != want {
		t.Fatalf("warnings = %q, want [%q]", snapshot.Warnings, want)
	}

	if _, err := manager.ConfigureSession(t.Context(), id, session.ConfigureSessionInput{
		ExpectedRevision: 2, Model: "openai-codex/gpt-5.4",
	}); !errors.Is(err, session.ErrInvalidInput) {
		t.Fatalf("switch to unlisted model error = %v", err)
	}
	result, err := manager.ConfigureSession(t.Context(), id, session.ConfigureSessionInput{
		ExpectedRevision: 2, Model: "openai-codex/gpt-6.1-sol",
	})
	if err != nil {
		t.Fatal(err)
	}
	if got := result.Session; got.ModelID != "gpt-6.1-sol" || got.ThinkingLevel != "low" || got.ConfigurationRevision != 3 {
		t.Fatalf("switched session = %s/%s %q revision %d", got.ModelProvider, got.ModelID, got.ThinkingLevel, got.ConfigurationRevision)
	}
}
