package session

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

func TestDeletionLogEvictsASubscriberThatFallsBehind(t *testing.T) {
	log := newDeletionLog()
	behind, err := log.subscribe()
	if err != nil {
		t.Fatal(err)
	}
	current, err := log.subscribe()
	if err != nil {
		t.Fatal(err)
	}
	if got := readDeletion(t, current, func() { log.publish("session_first") }); got != "session_first" {
		t.Fatalf("current subscriber read %q", got)
	}
	for index := range retainedDeletions {
		log.publish(fmt.Sprintf("session_%d", index))
	}
	// behind still needs session_first, which the ring no longer holds.
	if _, err := behind.Next(t.Context()); !errors.Is(err, ErrDeletionsBehind) {
		t.Fatalf("Next() past the retained deletions = %v, want ErrDeletionsBehind", err)
	}
	// current is exactly at the oldest retained deletion, so it reads all.
	for index := range retainedDeletions {
		id, err := current.Next(t.Context())
		if want := fmt.Sprintf("session_%d", index); err != nil || id != want {
			t.Fatalf("Next() = %q, %v; want %q", id, err, want)
		}
	}
}

func TestDeletionLogWakesAWaitingSubscriber(t *testing.T) {
	log := newDeletionLog()
	subscription, err := log.subscribe()
	if err != nil {
		t.Fatal(err)
	}
	if got := readDeletion(t, subscription, func() { log.publish("session_woken") }); got != "session_woken" {
		t.Fatalf("Next() = %q", got)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := subscription.Next(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("Next(cancelled) = %v", err)
	}
	log.close()
	log.publish("session_after_close")
	if _, err := subscription.Next(t.Context()); !errors.Is(err, ErrClosed) {
		t.Fatalf("Next() after close = %v, want ErrClosed", err)
	}
}

// readDeletion reads the next deletion while publish runs, so Next may wait
// for the wake or find the deletion already published.
func readDeletion(t *testing.T, subscription *DeletionSubscription, publish func()) string {
	t.Helper()
	type result struct {
		id  string
		err error
	}
	results := make(chan result, 1)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	go func() {
		id, err := subscription.Next(ctx)
		results <- result{id, err}
	}()
	publish()
	read := <-results
	if read.err != nil {
		t.Fatalf("Next() = %v", read.err)
	}
	return read.id
}
