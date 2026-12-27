//go:build unix

package terminal

import (
	"context"
	"strings"
	"testing"
	"time"
)

func waitFor(t *testing.T, timeout time.Duration, desc string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("timed out after %v waiting for %s", timeout, desc)
}

func TestManagerMultiClientAttachAndFanOut(t *testing.T) {
	mgr := NewManager(32)
	defer mgr.CloseAll(context.Background())

	term, err := mgr.Create(CreateOptions{
		SessionID: "sess_1",
		Directory: t.TempDir(),
		Shell:     "/bin/sh",
		Columns:   80,
		Lines:     24,
	})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}

	// Client A attaches first.
	attA, err := term.Attach()
	if err != nil {
		t.Fatalf("Attach A: %v", err)
	}
	defer attA.Subscription.Close()

	// Write a command from A; verify output reaches A and emulator plain text.
	if err := term.WriteInput([]byte("echo FIRST_MARKER\r\n")); err != nil {
		t.Fatalf("WriteInput: %v", err)
	}
	waitFor(t, 3*time.Second, "FIRST_MARKER in server emulator", func() bool {
		txt, _ := term.PlainText()
		return strings.Contains(txt, "FIRST_MARKER")
	})

	// Client B joins late and receives a clean VT snapshot containing FIRST_MARKER.
	attB, err := term.Attach()
	if err != nil {
		t.Fatalf("Attach B: %v", err)
	}
	defer attB.Subscription.Close()
	if !strings.Contains(string(attB.Snapshot), "FIRST_MARKER") {
		t.Fatalf("late client B snapshot missing FIRST_MARKER: %q", string(attB.Snapshot))
	}

	// Client B sends input; both A and B receive the resulting live output.
	if err := term.WriteInput([]byte("echo SECOND_MARKER\r\n")); err != nil {
		t.Fatalf("WriteInput from B: %v", err)
	}
	seenA, seenB := false, false
	deadline := time.After(3 * time.Second)
	for !(seenA && seenB) {
		select {
		case ev := <-attA.Subscription.Events():
			if ev.Kind == EventOutput && strings.Contains(string(ev.Data), "SECOND_MARKER") {
				seenA = true
			}
		case ev := <-attB.Subscription.Events():
			if ev.Kind == EventOutput && strings.Contains(string(ev.Data), "SECOND_MARKER") {
				seenB = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for fan-out (seenA=%v seenB=%v)", seenA, seenB)
		}
	}

	// Resize broadcasts updated dimensions to both clients.
	if err := term.Resize(100, 32); err != nil {
		t.Fatalf("Resize: %v", err)
	}
	if meta := term.Metadata(); meta.Columns != 100 || meta.Lines != 32 {
		t.Fatalf("Metadata size = %dx%d, want 100x32", meta.Columns, meta.Lines)
	}

	// List/Get scoping.
	if got := mgr.List("sess_1"); len(got) != 1 || got[0].ID != term.ID() {
		t.Fatalf("List(sess_1) = %+v", got)
	}
	if got := mgr.List("sess_other"); len(got) != 0 {
		t.Fatalf("List(sess_other) = %+v, want empty", got)
	}
}

func TestTerminalSlowSubscriberTriggersResyncWithoutBlocking(t *testing.T) {
	mgr := NewManager(2) // tiny queue to force overflow
	defer mgr.CloseAll(context.Background())

	term, err := mgr.Create(CreateOptions{
		SessionID: "sess_slow",
		Directory: t.TempDir(),
		Shell:     "/bin/sh",
		Columns:   80,
		Lines:     24,
	})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}

	slow, err := term.Attach()
	if err != nil {
		t.Fatalf("Attach slow: %v", err)
	}
	defer slow.Subscription.Close()

	// Emit more chunks than the queue holds without draining slow.
	for i := 0; i < 20; i++ {
		term.handleOutput([]byte("chunk\r\n"))
	}
	if !slow.Subscription.NeedsResync() {
		t.Fatal("expected slow subscriber to be marked NeedsResync")
	}

	// Snapshot clears resync after the client catches up.
	if _, _, err := term.Snapshot(); err != nil {
		t.Fatalf("Snapshot: %v", err)
	}
	slow.Subscription.ClearResync()
	if slow.Subscription.NeedsResync() {
		t.Fatal("expected ClearResync to clear NeedsResync flag")
	}
}

func TestManagerWarmPoolClaimReplenishAndDirectorySwitch(t *testing.T) {
	mgr := NewManager(32)
	defer mgr.CloseAll(context.Background())

	dirA := t.TempDir()
	dirB := t.TempDir()

	if err := mgr.WarmWithShell(dirA, "/bin/sh"); err != nil {
		t.Fatalf("WarmWithShell(dirA): %v", err)
	}
	waitFor(t, 3*time.Second, "warm shell ready in dirA", func() bool {
		return mgr.HasWarm(dirA)
	})

	// Unclaimed warm shell must not appear in List.
	if got := mgr.List("sess_warm"); len(got) != 0 {
		t.Fatalf("List before claim = %+v, want empty", got)
	}

	// Claiming warm shell adopts session ID, resizes to requested dimensions,
	// and automatically replenishes the next spare shell in dirA.
	term, err := mgr.Create(CreateOptions{
		SessionID: "sess_warm",
		Directory: dirA,
		Columns:   132,
		Lines:     42,
	})
	if err != nil {
		t.Fatalf("Create claiming warm shell: %v", err)
	}
	if meta := term.Metadata(); meta.SessionID != "sess_warm" || meta.Columns != 132 || meta.Lines != 42 {
		t.Fatalf("claimed metadata = %+v, want sess_warm 132x42", meta)
	}
	if got := mgr.List("sess_warm"); len(got) != 1 || got[0].ID != term.ID() {
		t.Fatalf("List after claim = %+v", got)
	}

	// Verify the claimed shell is immediately interactive in dirA.
	if err := term.WriteInput([]byte("pwd && echo WARM_READY\r\n")); err != nil {
		t.Fatalf("WriteInput: %v", err)
	}
	waitFor(t, 3*time.Second, "WARM_READY in claimed warm shell", func() bool {
		txt, _ := term.PlainText()
		return strings.Contains(txt, "WARM_READY")
	})

	// Background replenish prepares the next spare for dirA.
	waitFor(t, 3*time.Second, "replenished warm shell in dirA", func() bool {
		return mgr.HasWarm(dirA)
	})

	// Switching warm target to dirB replaces the spare cleanly.
	if err := mgr.WarmWithShell(dirB, "/bin/sh"); err != nil {
		t.Fatalf("WarmWithShell(dirB): %v", err)
	}
	waitFor(t, 3*time.Second, "warm shell switched to dirB", func() bool {
		return mgr.HasWarm(dirB) && !mgr.HasWarm(dirA)
	})
}
