package session_test

import (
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
func unavailableSession(t *testing.T, id string) (*session.Manager, string) {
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
	manager, err := session.NewManager(store, providers, staticRuntimeBundleBuilder("system"),
		session.WithDroidStoreDirectory(filepath.Join(base, "droids")))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	return manager, id
}

// A session whose saved model left the provider catalog still opens, keeps
// its saved model and thinking level, and reports that the model is gone.
func TestSessionOnAnUnavailableModelOpens(t *testing.T) {
	manager, id := unavailableSession(t, "session_cccccccccccccccccccccccccccccccc")

	snapshot, err := manager.Snapshot(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	if got := snapshot.Session; got.ID != id || got.ModelProvider != "openai" || got.ModelID != "removed-model" || got.ThinkingLevel != "high" || got.ConfigurationRevision != 1 {
		t.Fatalf("opened session = %+v", got)
	}
	want := "Model openai/removed-model is no longer available. Choose another model to continue."
	if len(snapshot.Warnings) != 1 || snapshot.Warnings[0] != want {
		t.Fatalf("warnings = %q, want [%q]", snapshot.Warnings, want)
	}
}

// Configuring a session whose model left the catalog works, because opening
// it no longer changes the saved configuration.
func TestConfigureSessionOnAnUnavailableModel(t *testing.T) {
	manager, id := unavailableSession(t, "session_dddddddddddddddddddddddddddddddd")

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

// Sending a message is where the missing model surfaces, as a provider error.
func TestUnavailableModelTurnReportsTheProviderError(t *testing.T) {
	manager, id := unavailableSession(t, "session_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")

	result, err := manager.RunPrompt(t.Context(), id, "hello")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(result.ErrorMessage, "Model openai/removed-model is no longer available") {
		t.Fatalf("prompt result = %+v", result)
	}
}

// A model the caller asks for but the catalog doesn't serve is an ordinary
// invalid request, not a claim that the session's own model is gone.
func TestUnknownRequestedModelKeepsItsOwnError(t *testing.T) {
	manager, id := unavailableSession(t, "session_ffffffffffffffffffffffffffffffff")

	_, err := manager.ConfigureSession(t.Context(), id, session.ConfigureSessionInput{
		ExpectedRevision: 1, Model: "openai/also-removed",
	})
	if !errors.Is(err, session.ErrInvalidInput) || errors.Is(err, session.ErrModelUnavailable) {
		t.Fatalf("ConfigureSession() error = %v, want plain invalid input", err)
	}
}

// A compaction model that left the catalog must not block opening a session
// whose own model is fine.
func TestUnavailableCompactionModelDoesNotBlockOpening(t *testing.T) {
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
	const id = "session_11111111111111111111111111111111"
	if _, err := store.CreateSession(t.Context(), session.NewSession{
		ID: id, ScratchpadOwnerID: id, CWD: base, Persistent: true,
		ModelProvider: "openai", ModelID: "gpt-4o-mini", ThinkingLevel: "off",
	}); err != nil {
		t.Fatal(err)
	}
	manager, err := session.NewManager(store, providers, staticRuntimeBundleBuilder("system"),
		session.WithDroidStoreDirectory(filepath.Join(base, "droids")),
		session.WithCompactionModel(func() string { return "openai/removed-compaction" }))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)

	snapshot, err := manager.Snapshot(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	want := "Compaction model openai/removed-compaction is no longer available; using the session's model."
	if len(snapshot.Warnings) != 1 || snapshot.Warnings[0] != want {
		t.Fatalf("warnings = %q, want [%q]", snapshot.Warnings, want)
	}
}
