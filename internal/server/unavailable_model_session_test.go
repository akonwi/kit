package server

import (
	"path/filepath"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/apphome"
	kitsession "github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

// A session whose saved model is no longer served still opens over the session
// API under its saved identity, and can then switch to a listed model.
func TestSessionOnAnUnavailableModelOpensOverTheAPI(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	const id = "session_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
	store, err := storage.Open(t.Context(), paths.Database)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.CreateSession(t.Context(), kitsession.NewSession{
		ID: id, ScratchpadOwnerID: id, CWD: t.TempDir(), Persistent: true,
		ModelProvider: "test", ModelID: "removed", ThinkingLevel: "high",
	}); err != nil {
		_ = store.Close()
		t.Fatal(err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	running := startTestDaemon(t, paths, &daemonEchoProviders{})
	defer stopTestDaemon(t, paths, running)
	client := localTransport(paths)
	defer client.CloseIdleConnections()

	snapshot, err := client.GetSessionSnapshot(t.Context(), id)
	if err != nil {
		t.Fatalf("GetSessionSnapshot() of a session on a removed model: %v", err)
	}
	if got := snapshot.Session; got.Model != "test/removed" || got.ThinkingLevel != "high" || got.ConfigurationRevision != 1 {
		t.Fatalf("opened session = %+v", got)
	}
	want := []string{"Model test/removed is no longer available. Choose another model to continue."}
	if len(snapshot.Warnings) != len(want) {
		t.Fatalf("warnings = %q, want %q", snapshot.Warnings, want)
	}
	for index := range want {
		if snapshot.Warnings[index] != want[index] {
			t.Fatalf("warnings = %q, want %q", snapshot.Warnings, want)
		}
	}

	configured, err := client.ConfigureSession(t.Context(), id, protocol.ConfigureSessionInput{
		ExpectedRevision: 1, Model: "test/echo-alt",
	})
	if err != nil {
		t.Fatalf("ConfigureSession() from the unavailable model: %v", err)
	}
	if got := configured.Session; got.Model != "test/echo-alt" || got.ConfigurationRevision != 2 {
		t.Fatalf("configured session = %+v", got)
	}
	reopened, err := client.GetSessionSnapshot(t.Context(), id)
	if err != nil {
		t.Fatal(err)
	}
	wantThinking := `Thinking level "high" is unavailable for test/echo-alt; using "off".`
	if reopened.Session.Model != "test/echo-alt" || len(reopened.Warnings) != 1 || reopened.Warnings[0] != wantThinking {
		t.Fatalf("reopened session = %+v warnings=%q", reopened.Session, reopened.Warnings)
	}
}
