package kittest_test

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/droidstest"
	"github.com/akonwi/kit/internal/kittest"
)

// A consumer owns the interface it needs; the production and fake droids
// satisfy the same public SDK methods without any provider seam.
type conversation interface {
	Prompt(context.Context, droids.Input, droids.PromptOptions) (droids.ExecutionHandle, error)
	Respond(context.Context, droids.InteractionID, droids.Answer) error
	Subscribe(context.Context, droids.SubscribeOptions) (droids.Subscription, error)
	Snapshot(context.Context, droids.SnapshotOptions) (droids.Snapshot, error)
}

var _ conversation = (*droids.Droid)(nil)
var _ conversation = (*droidstest.ScriptedDroid)(nil)

func promptInput(text string) droids.Input {
	return droids.Input{Content: []droids.InputContent{droids.TextInput{Text: text}}}
}

func TestScriptedApprovalAtSDKBoundary(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	script := kittest.Approval()
	fake, err := droidstest.NewScriptedDroid(script)
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	var sdk conversation = fake
	stream, err := sdk.Subscribe(ctx, droids.SubscribeOptions{IncludeTransient: true})
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	var cursor droids.EventSequence
	next := func() droids.Event {
		t.Helper()
		e := receive(t, ctx, stream)
		if e.Durable {
			cursor++
			if e.Sequence != cursor {
				t.Fatalf("durable event sequence = %d, want %d", e.Sequence, cursor)
			}
		} else if e.Sequence != 0 {
			t.Fatalf("transient event sequence = %d", e.Sequence)
		}
		return e.Event
	}
	if _, err := sdk.Prompt(ctx, promptInput("wrong prompt"), droids.PromptOptions{}); !errors.Is(err, droidstest.ErrUnexpectedInput) {
		t.Fatalf("unexpected prompt error = %v", err)
	}
	pendingTurn, err := sdk.Prompt(ctx, promptInput("Draft a release note"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if admitted, ok := next().(droids.LifecycleEvent); !ok || admitted.Kind != "turn.admitted" {
		t.Fatal("first event did not admit the turn")
	}
	pending, err := sdk.Snapshot(ctx, droids.SnapshotOptions{})
	if err != nil || pending.Active == nil || pending.Active.Status != droids.ExecutionWaiting || pending.Active.TurnID != pendingTurn.TurnID() || len(pending.Pending.Interactions) != 2 {
		t.Fatalf("waiting snapshot = %+v, %v", pending, err)
	}
	first, second := pending.Pending.Interactions[0].ID, pending.Pending.Interactions[1].ID
	for i, request := range pending.Pending.Interactions {
		raised, ok := next().(droids.InteractionRequested)
		if !ok || raised.Interaction.ID != request.ID || raised.Interaction.Question.Title != ([]string{"Include implementation details?", "Include the summary?"})[i] {
			t.Fatalf("interaction requested = %+v", raised)
		}
	}
	if pending.LastEvent != cursor {
		t.Fatalf("snapshot cursor = %d, want %d", pending.LastEvent, cursor)
	}
	if err := sdk.Respond(ctx, second, droids.Answer{Declined: true}); !errors.Is(err, droidstest.ErrUnexpectedInput) {
		t.Fatalf("unexpected answer error = %v", err)
	}
	if err := sdk.Respond(ctx, first, droids.Answer{Declined: true}); err != nil {
		t.Fatal(err)
	}
	if settled, ok := next().(droids.InteractionSettled); !ok || settled.ID != first || settled.Settlement.Status != droids.InteractionDeclined {
		t.Fatalf("first settlement = %+v", settled)
	}
	if err := sdk.Respond(ctx, first, droids.Answer{Declined: true}); !errors.Is(err, droids.ErrInteractionNotFound) {
		t.Fatalf("duplicate response error = %v", err)
	}
	remaining, err := fake.Interactions(ctx)
	if err != nil || len(remaining) != 1 || remaining[0].ID != second {
		t.Fatalf("pending after decline = %+v, %v", remaining, err)
	}
	waitCtx, cancelWait := context.WithCancel(ctx)
	cancelWait()
	if _, err := pendingTurn.Wait(waitCtx); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled wait = %v", err)
	}
	confirmed := true
	if err := sdk.Respond(ctx, second, droids.Answer{Confirmed: &confirmed}); err != nil {
		t.Fatal(err)
	}
	confirmed = false // the published answer and capture must own their copies
	if settled, ok := next().(droids.InteractionSettled); !ok || settled.ID != second || settled.Settlement.Status != droids.InteractionAnswered ||
		settled.Settlement.Answer.Confirmed == nil || !*settled.Settlement.Answer.Confirmed {
		t.Fatalf("second settlement = %+v", settled)
	}
	start, ok := next().(droids.MessageStart)
	if !ok {
		t.Fatal("assistant message did not start")
	}
	messageID := start.Message.(droids.AssistantMessage).ID
	for _, chunk := range []string{"Draft ", "is ready."} {
		delta, ok := next().(droids.MessageDelta)
		if !ok || delta.MessageID != messageID || delta.Stream != (droids.StreamTextDelta{Delta: chunk}) {
			t.Fatalf("delta = %+v, want %q", delta, chunk)
		}
	}
	if end, ok := next().(droids.MessageEnd); !ok || end.Message.(droids.AssistantMessage).Text() != strings.Join([]string{"Draft ", "is ready."}, "") {
		t.Fatalf("message end = %+v", end)
	}
	for _, kind := range []string{"message.persisted", "turn.settled"} {
		if event, ok := next().(droids.LifecycleEvent); !ok || event.Kind != kind {
			t.Fatalf("lifecycle event = %+v, want %s", event, kind)
		}
	}
	outcome, err := pendingTurn.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionCompleted || string(outcome.FinalMessage.ID) != messageID {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	captured := fake.Submissions()
	if len(captured) != 3 || captured[0].Text != "Draft a release note" || captured[1].InteractionID != first || !captured[1].Answer.Declined ||
		captured[2].InteractionID != second || captured[2].Answer.Confirmed == nil || !*captured[2].Answer.Confirmed {
		t.Fatalf("captured = %+v", captured)
	}

	replay, err := sdk.Subscribe(ctx, droids.SubscribeOptions{After: pending.LastEvent, IncludeTransient: true})
	if err != nil {
		t.Fatal(err)
	}
	replay.Close()
	var sequences []droids.EventSequence
	for event := range replay.Events() {
		if !event.Durable {
			t.Fatal("replayed a transient event")
		}
		sequences = append(sequences, event.Sequence)
	}
	if !slices.Equal(sequences, []droids.EventSequence{cursor - 3, cursor - 2, cursor - 1, cursor}) {
		t.Fatalf("replayed sequences = %v, last cursor %d", sequences, cursor)
	}
}

func receive(t *testing.T, ctx context.Context, sub droids.Subscription) droids.EventEnvelope {
	t.Helper()
	select {
	case e, ok := <-sub.Events():
		if !ok {
			t.Fatalf("subscription closed: %v", sub.Err())
		}
		return e
	case <-ctx.Done():
		t.Fatal(ctx.Err())
		return droids.EventEnvelope{}
	}
}

func TestScriptedPartialFailureAtSDKBoundary(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	fake, err := droidstest.NewScriptedDroid(kittest.PartialFailure())
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	stream, err := fake.Subscribe(ctx, droids.SubscribeOptions{IncludeTransient: true})
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	failed, err := fake.Prompt(ctx, promptInput("Summarize the report"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	retried, err := fake.Prompt(ctx, promptInput("Try again"), droids.PromptOptions{})
	if err != nil || failed.TurnID() == retried.TurnID() {
		t.Fatalf("second prompt did not start a new turn: %v", err)
	}
	first, err := failed.Wait(ctx)
	if err != nil || first.Status != droids.ExecutionFailed || first.Error == nil || first.Error.Message != "Upstream closed mid-reply" || first.FinalMessage == nil {
		t.Fatalf("failed outcome = %+v, %v", first, err)
	}
	partial := first.FinalMessage.Message.(droids.AssistantMessage)
	if partial.Text() != "The report shows" || partial.StopReason != droids.StopReasonError {
		t.Fatalf("partial message = %+v", partial)
	}
	second, err := retried.Wait(ctx)
	if err != nil || second.Status != droids.ExecutionCompleted || second.FinalMessage == nil || second.FinalMessage.Message.(droids.AssistantMessage).Text() != "Here is the summary." {
		t.Fatalf("second outcome = %+v, %v", second, err)
	}
	var order []string
	stream.Close() // drain the whole buffered trace and reject extras
	for envelope := range stream.Events() {
		switch event := envelope.Event.(type) {
		case droids.LifecycleEvent:
			order = append(order, event.Kind)
		case droids.MessageStart:
			order = append(order, "start")
		case droids.MessageDelta:
			order = append(order, event.Stream.(droids.StreamTextDelta).Delta)
		case droids.MessageEnd:
			order = append(order, string(event.Message.(droids.AssistantMessage).StopReason))
		default:
			t.Fatalf("unexpected event: %#v", event)
		}
	}
	want := []string{"turn.admitted", "start", "The report ", "shows", "error", "message.persisted", "turn.settled",
		"turn.admitted", "start", "Here is the summary.", "stop", "message.persisted", "turn.settled"}
	if !slices.Equal(order, want) {
		t.Fatalf("events = %#v, want %#v", order, want)
	}
}

func TestScriptedToolWithBoundariesAtSDKBoundary(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	fake, err := droidstest.NewScriptedDroid(kittest.ToolWithBoundaries())
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	initial, err := fake.Snapshot(ctx, droids.SnapshotOptions{})
	if err != nil || initial.Pending.Boundary != 1 || initial.Pending.Boundaries[0].Message.ID != "initial" {
		t.Fatalf("initial snapshot = %+v, %v", initial, err)
	}
	if status, err := fake.BoundaryStatus(ctx, "initial"); err != nil || status != (droids.BoundaryStatus{Received: true, Pending: true}) {
		t.Fatalf("initial boundary status = %+v, %v", status, err)
	}
	stream, err := fake.Subscribe(ctx, droids.SubscribeOptions{IncludeTransient: true})
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	turn, err := fake.Prompt(ctx, promptInput("Check the inventory"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if status, err := fake.BoundaryStatus(ctx, "update"); err != nil || status != (droids.BoundaryStatus{Received: true, TurnID: turn.TurnID()}) {
		t.Fatalf("consumed boundary status = %+v, %v", status, err)
	}
	outcome, err := turn.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionCompleted || outcome.FinalMessage.Message.(droids.AssistantMessage).Text() != "There are 12 pencils." {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	var trace []string
	stream.Close()
	for envelope := range stream.Events() {
		switch event := envelope.Event.(type) {
		case droids.LifecycleEvent:
			if event.Kind == "boundary.accepted" || event.Kind == "boundary.consumed" {
				trace = append(trace, event.Kind)
			}
		case droids.MessageDelta:
			if planned, ok := event.Stream.(droids.StreamToolCallEnd); ok {
				trace = append(trace, "planned")
				if string(planned.ToolCall.Arguments) != `{"item":"pencil"}` {
					t.Fatalf("planned = %+v", planned)
				}
				planned.ToolCall.Arguments[0] = 0 // event must not alias durable history
			}
		case droids.ToolExecutionStart:
			trace = append(trace, "started")
			if event.ToolCallID != "lookup-1" || string(event.Arguments) != `{"item":"pencil"}` {
				t.Fatalf("started = %+v", event)
			}
		case droids.ToolExecutionEnd:
			trace = append(trace, "ended")
			if event.ToolCallID != "lookup-1" || event.Result.Content[0] != (droids.TextContent{Text: "12 pencils"}) {
				t.Fatalf("ended = %+v", event)
			}
		}
	}
	want := []string{"boundary.accepted", "boundary.consumed", "planned", "boundary.accepted", "started", "ended", "boundary.consumed"}
	if !slices.Equal(trace, want) {
		t.Fatalf("trace = %v, want %v", trace, want)
	}
	state, err := fake.Snapshot(ctx, droids.SnapshotOptions{})
	if err != nil || state.Pending.Boundary != 0 || len(state.Recent.Messages) != 6 {
		t.Fatalf("final snapshot = %+v, %v", state, err)
	}
	planned := state.Recent.Messages[2].Message.(droids.AssistantMessage)
	if planned.StopReason != droids.StopReasonToolUse || string(planned.ToolCalls()[0].Arguments) != `{"item":"pencil"}` {
		t.Fatalf("persisted call = %+v", planned)
	}
	if initial := state.Recent.Messages[0].Message.(droids.ContextMessage); initial.BoundaryID != "initial" {
		t.Fatalf("pre-admission boundary = %+v", initial)
	}
	if got := state.Recent.Messages[4].Message.(droids.ContextMessage); got.BoundaryID != "update" || got.Content[0] != (droids.TextInput{Text: "[fixture_note from fixture]"}) {
		t.Fatalf("materialized context = %+v", got)
	}
}
