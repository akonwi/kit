package session_test

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

// unavailableSession starts a persistent session on a model the provider
// registry does not serve and returns its manager and id. The caller closes the
// manager.
func unavailableSession(t *testing.T, id string, options ...session.ManagerOption) (*session.Manager, string) {
	t.Helper()
	base := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(base, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers, err := droids.NewProviders(droids.OpenAI{APIKey: "test"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.CreateSession(t.Context(), session.NewSession{
		ID: id, ScratchpadOwnerID: id, CWD: base, Persistent: true,
		ModelProvider: "openai", ModelID: "removed-model", ThinkingLevel: "high",
	}); err != nil {
		t.Fatal(err)
	}
	options = append(options, session.WithDroidStoreDirectory(filepath.Join(base, "droids")))
	manager, err := session.NewManager(store, providers, staticRuntimeBundleBuilder("system"), options...)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	return manager, id
}

// A session whose saved model left the provider catalog opens on the fallback
// model, keeps its identity, and reports the switch instead of failing.
func TestSessionOnAnUnavailableModelOpensOnTheFallback(t *testing.T) {
	manager, id := unavailableSession(t, "session_cccccccccccccccccccccccccccccccc",
		session.WithFallbackModel(func(context.Context) (string, error) { return "openai/gpt-4o-mini", nil }))

	snapshot, err := manager.Snapshot(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	if got := snapshot.Session; got.ID != id || got.ModelProvider != "openai" || got.ModelID != "gpt-4o-mini" || got.ThinkingLevel != "off" || got.ConfigurationRevision != 2 {
		t.Fatalf("opened session = %+v", got)
	}
	want := []string{
		"Model openai/removed-model is no longer available; this session now uses openai/gpt-4o-mini.",
		`Thinking level "high" is unavailable for openai/gpt-4o-mini; using "off".`,
	}
	if len(snapshot.Warnings) != len(want) {
		t.Fatalf("warnings = %q, want %q", snapshot.Warnings, want)
	}
	for index := range want {
		if snapshot.Warnings[index] != want[index] {
			t.Fatalf("warnings = %q, want %q", snapshot.Warnings, want)
		}
	}
}

// Configuring a session whose model left the catalog works without opening it
// first: the revision the caller holds predates the load's fallback switch.
func TestConfigureSessionAfterAnUnavailableModelLoad(t *testing.T) {
	manager, id := unavailableSession(t, "session_dddddddddddddddddddddddddddddddd",
		session.WithFallbackModel(func(context.Context) (string, error) { return "openai/gpt-4o-mini", nil }))

	result, err := manager.ConfigureSession(t.Context(), id, session.ConfigureSessionInput{
		ExpectedRevision: 1, Model: "openai/gpt-4o-mini",
	})
	if err != nil {
		t.Fatal(err)
	}
	if got := result.Session; got.ModelID != "gpt-4o-mini" || got.ConfigurationRevision != 2 {
		t.Fatalf("configured session = %+v", got)
	}
}

// Without a fallback resolver the unavailable model keeps failing as invalid
// input rather than as an internal error.
func TestSessionOnAnUnavailableModelWithoutFallbackFailsAsInvalidInput(t *testing.T) {
	manager, id := unavailableSession(t, "session_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")

	_, err := manager.Snapshot(t.Context(), id)
	if !errors.Is(err, session.ErrInvalidInput) || !errors.Is(err, session.ErrModelUnavailable) {
		t.Fatalf("Snapshot() error = %v, want invalid input for an unavailable model", err)
	}
	if !strings.Contains(err.Error(), `unknown model "openai/removed-model"`) {
		t.Fatalf("Snapshot() error = %v, want the model named", err)
	}
}
