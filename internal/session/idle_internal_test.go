package session

import (
	"context"
	"errors"
	"testing"
	"time"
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
	if err := manager.beginAdmission(t.Context()); !errors.Is(err, ErrClosed) {
		t.Fatalf("beginAdmission() after stopping = %v, want ErrClosed", err)
	}
	if !manager.refusesWork() {
		t.Fatal("a stopped manager accepts peer queries and mailbox deliveries")
	}
}

func TestStopIfIdleCountsAnAdmissionThatOutlastsItsRequest(t *testing.T) {
	manager := &Manager{}
	if err := manager.beginAdmission(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	count, err := manager.StopIfIdle(ctx)
	if err != nil || count != (ActivityCount{Working: 1}) {
		t.Fatalf("StopIfIdle() while a prompt is admitted = %+v, %v; want 1 working", count, err)
	}
	// Admission resumed.
	if err := manager.beginAdmission(t.Context()); err != nil {
		t.Fatalf("beginAdmission() after a busy StopIfIdle = %v", err)
	}
	manager.endAdmission()
	manager.endAdmission()
	if count, err = manager.StopIfIdle(t.Context()); err != nil || !count.Idle() {
		t.Fatalf("StopIfIdle() after the admission = %+v, %v; want idle", count, err)
	}
}

func TestAnAdmissionWaitingOnStopIfIdleEndsWithItsRequest(t *testing.T) {
	manager := &Manager{}
	gate, err := manager.holdAdmissions(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer close(gate)
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	if err := manager.beginAdmission(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("beginAdmission() while held = %v, want its deadline", err)
	}
}
