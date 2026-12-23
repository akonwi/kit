package session

import (
	"errors"
	"testing"
)

func TestStopIfIdleCountsASessionBeingTransitioned(t *testing.T) {
	manager := &Manager{}
	if err := manager.beginTransition("session_a"); err != nil {
		t.Fatal(err)
	}
	count, err := manager.StopIfIdle(t.Context())
	if err != nil || count != (ActivityCount{Working: 1}) {
		t.Fatalf("StopIfIdle() during a reload = %+v, %v; want 1 working", count, err)
	}
	manager.endTransition("session_a")
	if count, err = manager.StopIfIdle(t.Context()); err != nil || !count.Idle() {
		t.Fatalf("StopIfIdle() after the reload = %+v, %v; want idle", count, err)
	}
	if err := manager.beginTransition("session_a"); !errors.Is(err, ErrClosed) {
		t.Fatalf("beginTransition() after stopping = %v, want ErrClosed", err)
	}
	if err := manager.beginAdmission(); !errors.Is(err, ErrClosed) {
		t.Fatalf("beginAdmission() after stopping = %v, want ErrClosed", err)
	}
	if !manager.refusesWork() {
		t.Fatal("a stopped manager accepts peer messages and mailbox deliveries")
	}
}

func TestStopIfIdleCountsAnAdmissionInProgressAsWorking(t *testing.T) {
	manager := &Manager{}
	if err := manager.beginAdmission(); err != nil {
		t.Fatal(err)
	}
	count, err := manager.StopIfIdle(t.Context())
	if err != nil || count != (ActivityCount{Working: 1}) {
		t.Fatalf("StopIfIdle() while a prompt is admitted = %+v, %v; want 1 working", count, err)
	}
	// Other work is still admitted.
	if err := manager.beginAdmission(); err != nil {
		t.Fatalf("beginAdmission() after a busy StopIfIdle = %v", err)
	}
	manager.endAdmission()
	manager.endAdmission()
	if count, err = manager.StopIfIdle(t.Context()); err != nil || !count.Idle() {
		t.Fatalf("StopIfIdle() after the admission = %+v, %v; want idle", count, err)
	}
}

// Unread peer messages will start a turn, unless they wait behind a queue
// that is itself waiting on its user.
func TestStopIfIdleCountsUnreadPeerMessagesAsWorking(t *testing.T) {
	loaded := &runtime{}
	loaded.reactionsPending.Store(true)
	manager := &Manager{runtimes: map[string]*runtime{"session_a": loaded}}
	count, err := manager.busy(t.Context())
	if err != nil || count != (ActivityCount{Working: 1}) {
		t.Fatalf("busy() with unread peer messages = %+v, %v; want 1 working", count, err)
	}
	loaded.queuedFollowUps = []queuedFollowUpEntry{{id: "queued_test"}}
	loaded.queueBlocked = true
	if count, err = manager.busy(t.Context()); err != nil || !count.Idle() {
		t.Fatalf("busy() behind a blocked queue = %+v, %v; want idle", count, err)
	}
}
