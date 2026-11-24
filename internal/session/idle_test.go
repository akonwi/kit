package session_test

import (
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

func newIdleTestManager(t *testing.T, providers *authorityProviders, ids ...string) *session.Manager {
	t.Helper()
	root := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	manager, err := session.NewManager(store, providers, staticRuntimeBundleBuilder("system"), session.WithDroidStoreDirectory(filepath.Join(root, "droids")))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	for _, id := range ids {
		if _, err := manager.Create(t.Context(), session.CreateInput{ID: id, CWD: root, Model: "test/echo", Temporary: id == idleTemporary}); err != nil {
			t.Fatal(err)
		}
	}
	return manager
}

const (
	idleSaved     = "session_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	idleOther     = "session_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	idleTemporary = "session_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
)

func TestStopIfIdleKeepsABusyServerAdmittingAndStopsAnIdleOne(t *testing.T) {
	providers := &authorityProviders{block: make(chan struct{}), started: make(chan struct{})}
	manager := newIdleTestManager(t, providers, idleSaved, idleOther, idleTemporary)
	reservation, err := manager.StartPrompt(t.Context(), idleSaved, "keep running")
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-providers.started:
	case <-time.After(5 * time.Second):
		t.Fatal("provider did not start")
	}
	// A temporary session's command is work a stop would lose, though
	// Activity doesn't report it.
	const command = "bash_0123456789abcdef0123456789abcdef"
	if _, err := manager.StartBash(t.Context(), idleTemporary, command, "sleep 30", false); err != nil {
		t.Fatal(err)
	}

	count, err := manager.StopIfIdle(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if count != (session.ActivityCount{Working: 2}) {
		t.Fatalf("StopIfIdle() = %+v, want 2 working", count)
	}
	// A busy server keeps admitting work.
	const second = "bash_abcdef0123456789abcdef0123456789"
	if _, err := manager.StartBash(t.Context(), idleOther, second, "true", false); err != nil {
		t.Fatalf("StartBash after a busy StopIfIdle: %v", err)
	}

	if err := manager.Abort(t.Context(), idleSaved, reservation.RunID); err != nil {
		t.Fatal(err)
	}
	close(providers.block)
	if err := manager.AbortBash(t.Context(), idleTemporary, command); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		count, err = manager.StopIfIdle(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		if count.Idle() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("StopIfIdle() = %+v after the work ended", count)
		}
		time.Sleep(10 * time.Millisecond)
	}

	// A stopping server refuses new work, and a second request.
	if _, err := manager.StartPrompt(t.Context(), idleOther, "too late"); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("StartPrompt after StopIfIdle = %v, want ErrClosed", err)
	}
	if _, err := manager.StartBash(t.Context(), idleOther, "bash_fedcba9876543210fedcba9876543210", "true", false); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("StartBash after StopIfIdle = %v, want ErrClosed", err)
	}
	if _, err := manager.StopIfIdle(t.Context()); !errors.Is(err, session.ErrClosed) {
		t.Fatalf("second StopIfIdle = %v, want ErrClosed", err)
	}
}

// A prompt submitted while StopIfIdle checks is either admitted, and the
// server is busy, or refused because the server stops. Never both.
func TestStopIfIdleNeverStopsAServerThatAdmittedAPrompt(t *testing.T) {
	for range 25 {
		providers := &authorityProviders{block: make(chan struct{}), started: make(chan struct{})}
		manager := newIdleTestManager(t, providers, idleSaved)
		var (
			wait      sync.WaitGroup
			count     session.ActivityCount
			stopErr   error
			promptErr error
		)
		wait.Add(2)
		go func() {
			defer wait.Done()
			count, stopErr = manager.StopIfIdle(t.Context())
		}()
		go func() {
			defer wait.Done()
			_, promptErr = manager.StartPrompt(t.Context(), idleSaved, "race")
		}()
		wait.Wait()
		if stopErr != nil {
			t.Fatal(stopErr)
		}
		switch {
		case promptErr == nil && count.Idle():
			t.Fatal("StopIfIdle stopped a server that admitted a prompt")
		case promptErr != nil && !count.Idle():
			t.Fatalf("StopIfIdle reported %+v, but the prompt was refused: %v", count, promptErr)
		case promptErr != nil && !errors.Is(promptErr, session.ErrClosed):
			t.Fatalf("StartPrompt = %v, want ErrClosed", promptErr)
		}
		close(providers.block)
	}
}
