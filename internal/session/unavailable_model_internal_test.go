package session

import (
	"testing"

	"github.com/akonwi/kit/droids"
)

// A stream's events are read once, so asking again returns the same channel
// rather than replaying the terminal error.
func TestUnavailableModelStreamReturnsOneEventChannel(t *testing.T) {
	stream := newUnavailableModelStream(droids.AssistantMessage{Provider: "test", Model: "removed", StopReason: droids.StopReasonError})
	if stream.Events() != stream.Events() {
		t.Fatal("Events() returned different channels")
	}
	for range stream.Events() {
	}
	if got := stream.Result(); got.StopReason != droids.StopReasonError {
		t.Fatalf("result = %+v", got)
	}
}
