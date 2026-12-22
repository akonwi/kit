package kit_test

import (
	"context"
	"errors"
	"reflect"
	"testing"
	"time"

	kit "github.com/akonwi/kit/api"
	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/kittest"
)

func TestScriptedApprovalOverSessionAPI(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	script := kittest.Approval()
	server := kittest.NewServer(t, script)
	client, err := kit.Connect(ctx, kit.Endpoint(server.URL, kit.AccessToken("unused-test-token")))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	session, err := client.Attach(ctx, kittest.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	submission, err := session.SendMessage(ctx, kit.Message{Text: "Draft a release note"})
	if err != nil || submission.Turn == nil || submission.Queued {
		t.Fatalf("initial submission = %+v, %v", submission, err)
	}

	watchCtx, stopWatch := context.WithCancel(ctx)
	defer stopWatch()
	watch, err := session.Watch(watchCtx)
	if err != nil {
		t.Fatal(err)
	}
	defer watch.Close()
	next := func() kit.SessionUpdate {
		t.Helper()
		select {
		case update, ok := <-watch.Updates():
			if !ok {
				t.Fatalf("watch ended early: %v", watch.Err())
			}
			return update
		case <-ctx.Done():
			t.Fatal(ctx.Err())
			return kit.SessionUpdate{}
		}
	}
	initial := next().Snapshot
	if initial == nil || initial.ActiveTurnID != submission.Turn.ID() || initial.EventCursor != 4 || len(initial.PendingInteractions) != 2 {
		t.Fatalf("initial snapshot = %+v", initial)
	}
	first, second := initial.PendingInteractions[0], initial.PendingInteractions[1]
	if first.ID == second.ID || first.Title != "Include implementation details?" || second.Title != "Include the summary?" {
		t.Fatalf("initial interactions = %+v", initial.PendingInteractions)
	}

	confirmed := true
	err = session.RespondInteraction(ctx, protocol.InteractionResponse{RequestID: first.ID, Confirmed: &confirmed})
	var rejected *kit.ServerError
	if !errors.As(err, &rejected) || rejected.Code != "conflict" || len(server.Submissions()) != 1 {
		t.Fatalf("unexpected response was not rejected: %v; captured %+v", err, server.Submissions())
	}
	if err := session.RespondInteraction(ctx, protocol.InteractionResponse{RequestID: first.ID, Cancelled: true}); err != nil {
		t.Fatal(err)
	}
	cursor := initial.EventCursor
	expect := func(payload protocol.SessionEventPayload) {
		t.Helper()
		update := next()
		cursor++
		if len(update.Events) != 1 || update.Events[0].Sequence != cursor || update.Events[0].StreamID != initial.EventStreamID ||
			update.Events[0].TurnID != submission.Turn.ID() || !reflect.DeepEqual(update.Events[0].Payload, payload) {
			t.Fatalf("update = %+v, want sequence %d, payload %#v", update, cursor, payload)
		}
	}
	expect(protocol.InteractionResolvedEvent{InteractionID: first.ID, InteractionResolution: "user_cancelled"})
	pending, err := session.Snapshot(ctx)
	if err != nil || pending.ActiveTurnID != initial.ActiveTurnID || len(pending.PendingInteractions) != 1 || pending.PendingInteractions[0].ID != second.ID || pending.EventCursor != cursor {
		t.Fatalf("snapshot after decline = %+v, %v", pending, err)
	}
	if err := session.RespondInteraction(ctx, protocol.InteractionResponse{RequestID: second.ID, Confirmed: &confirmed}); err != nil {
		t.Fatal(err)
	}
	expect(protocol.InteractionResolvedEvent{InteractionID: second.ID, InteractionResolution: "answered"})
	start := next().Events
	if len(start) != 1 || start[0].Sequence != cursor+1 || start[0].Kind() != protocol.SessionEventAssistantStarted {
		t.Fatalf("assistant start = %+v", start)
	}
	cursor++
	messageID := start[0].Payload.(protocol.AssistantStartedEvent).MessageID
	for _, chunk := range []string{"Draft ", "is ready."} {
		expect(protocol.AssistantTextDeltaEvent{MessageID: messageID, Delta: chunk})
	}
	expect(protocol.AssistantCompletedEvent{MessageID: messageID, Text: "Draft is ready."})
	expect(protocol.TurnCompletedEvent{Status: protocol.TurnStatusCompleted})
	outcome, err := submission.Turn.Wait(ctx)
	if err != nil || outcome.Status != protocol.TurnStatusCompleted || outcome.Text != "Draft is ready." {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	final, err := session.Snapshot(ctx)
	if err != nil || final.EventCursor != cursor || final.ActiveTurnID != "" || len(final.PendingInteractions) != 0 || len(final.Messages) != 2 || final.Messages[1].ID != messageID {
		t.Fatalf("final snapshot = %+v, %v", final, err)
	}
	captured := server.Submissions()
	if len(captured) != 3 || captured[0].Text != "Draft a release note" || string(captured[1].InteractionID) != first.ID || !captured[1].Answer.Declined ||
		string(captured[2].InteractionID) != second.ID || captured[2].Answer.Confirmed == nil || !*captured[2].Answer.Confirmed {
		t.Fatalf("captured submissions = %+v", captured)
	}
	stopWatch()
	select {
	case _, ok := <-watch.Updates():
		if ok || watch.Err() != nil {
			t.Fatalf("watch should close on cancel: %v", watch.Err())
		}
	case <-ctx.Done():
		t.Fatal("watch did not close on cancellation")
	}
}

func TestScriptedPartialFailureOverSessionAPI(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	server := kittest.NewServer(t, kittest.PartialFailure())
	client, err := kit.Connect(ctx, kit.Endpoint(server.URL, kit.AccessToken("unused-test-token")))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	session, err := client.Attach(ctx, kittest.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	watch, err := session.Watch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer watch.Close()
	first, err := session.SendMessage(ctx, kit.Message{Text: "Summarize the report"})
	if err != nil || first.Turn == nil {
		t.Fatalf("first submission = %+v, %v", first, err)
	}
	second, err := session.SendMessage(ctx, kit.Message{Text: "Try again"})
	if err != nil || second.Turn == nil || first.Turn.ID() == second.Turn.ID() {
		t.Fatalf("second submission = %+v, %v", second, err)
	}
	failed, err := first.Turn.Wait(ctx)
	if err != nil || failed.Status != protocol.TurnStatusFailed || failed.ErrorMessage != "Upstream closed mid-reply" {
		t.Fatalf("failed outcome = %+v, %v", failed, err)
	}
	completed, err := second.Turn.Wait(ctx)
	if err != nil || completed.Status != protocol.TurnStatusCompleted || completed.Text != "Here is the summary." {
		t.Fatalf("second outcome = %+v, %v", completed, err)
	}
	var cursor int64
	var started string
	var observed []string
	for {
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case update, ok := <-watch.Updates():
			if !ok {
				t.Fatalf("watch ended early: %v", watch.Err())
			}
			for _, event := range update.Events {
				cursor++
				if event.Sequence != cursor {
					t.Fatalf("event sequence = %d, want %d", event.Sequence, cursor)
				}
				switch payload := event.Payload.(type) {
				case protocol.AssistantStartedEvent:
					started = payload.MessageID
				case protocol.AssistantTextDeltaEvent:
					if payload.MessageID != started {
						t.Fatalf("delta belongs to %q, want %q", payload.MessageID, started)
					}
					observed = append(observed, payload.Delta)
				case protocol.TurnCompletedEvent:
					observed = append(observed, string(payload.Status))
					if event.TurnID == first.Turn.ID() && payload.ErrorMessage != failed.ErrorMessage {
						t.Fatalf("failure event = %+v", payload)
					}
					if event.TurnID == second.Turn.ID() {
						want := []string{"The report ", "shows", "failed", "Here is the summary.", "completed"}
						if !reflect.DeepEqual(observed, want) {
							t.Fatalf("wire trace = %#v, want %#v", observed, want)
						}
						snapshot, err := session.Snapshot(ctx)
						if err != nil || len(snapshot.Messages) != 4 || snapshot.Messages[1].TextContent() != "The report shows" || snapshot.Messages[1].ErrorMessage != failed.ErrorMessage {
							t.Fatalf("terminal snapshot = %+v, %v", snapshot, err)
						}
						return
					}
				}
			}
		}
	}
}

func TestScriptedToolWithBoundariesOverSessionAPI(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	server := kittest.NewServer(t, kittest.ToolWithBoundaries())
	client, err := kit.Connect(ctx, kit.Endpoint(server.URL, kit.AccessToken("unused-test-token")))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	session, err := client.Attach(ctx, kittest.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	watch, err := session.Watch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer watch.Close()
	next := func() kit.SessionUpdate {
		t.Helper()
		select {
		case update, ok := <-watch.Updates():
			if !ok {
				t.Fatalf("watch ended: %v", watch.Err())
			}
			return update
		case <-ctx.Done():
			t.Fatal(ctx.Err())
			return kit.SessionUpdate{}
		}
	}
	initial := next().Snapshot
	if initial == nil || initial.EventCursor != 1 || len(initial.Messages) != 1 || initial.Messages[0].BoundaryID != "initial" || initial.Messages[0].TurnID != "" {
		t.Fatalf("initial snapshot = %+v", initial)
	}
	submission, err := session.SendMessage(ctx, kit.Message{Text: "Check the inventory"})
	if err != nil || submission.Turn == nil {
		t.Fatalf("submission = %+v, %v", submission, err)
	}
	var order []protocol.SessionEventKind
	var planned, started, completed string
	for {
		update := next()
		if len(update.Events) != 1 {
			t.Fatalf("expected one event: %+v", update)
		}
		event := update.Events[0]
		order = append(order, event.Kind())
		switch payload := event.Payload.(type) {
		case protocol.ToolPlannedEvent:
			planned = payload.ToolCallID
			if payload.Arguments != `{"item":"pencil"}` {
				t.Fatalf("planned = %+v", payload)
			}
		case protocol.ToolStartedEvent:
			started = payload.ToolCallID
		case protocol.ToolCompletedEvent:
			completed = payload.ToolCallID
			if len(payload.Content) != 1 || !reflect.DeepEqual(payload.Content[0], protocol.TextBlock("12 pencils")) {
				t.Fatalf("tool result = %+v", payload)
			}
		case protocol.BoundaryCreatedEvent:
			if event.TurnID != "" || payload.BoundaryID != "update" || len(payload.Content) != 2 || !reflect.DeepEqual(payload.Content[0], protocol.TextBlock("[fixture_note from fixture]")) || !reflect.DeepEqual(payload.Content[1], protocol.TextBlock("Count verified.")) {
				t.Fatalf("boundary event = %+v: %+v", event, payload)
			}
		}
		if event.Kind() == protocol.SessionEventTurnCompleted {
			break
		}
	}
	want := []protocol.SessionEventKind{protocol.SessionEventTurnStarted, protocol.SessionEventUserMessageAdded, protocol.SessionEventAssistantStarted,
		protocol.SessionEventToolPlanned, protocol.SessionEventBoundaryCreated, protocol.SessionEventAssistantCompleted, protocol.SessionEventToolStarted,
		protocol.SessionEventToolCompleted, protocol.SessionEventAssistantStarted, protocol.SessionEventAssistantTextDelta, protocol.SessionEventAssistantCompleted, protocol.SessionEventTurnCompleted}
	if !reflect.DeepEqual(order, want) || planned != "lookup-1" || started != planned || completed != planned {
		t.Fatalf("trace %v, tool IDs %q/%q/%q", order, planned, started, completed)
	}
	state, err := session.Snapshot(ctx)
	if err != nil || len(state.Messages) != 6 || state.Messages[0].BoundaryID != "initial" || state.Messages[0].TurnID != submission.Turn.ID() ||
		state.Messages[3].Role != "tool" || state.Messages[3].ToolCallID != planned || state.Messages[4].BoundaryID != "update" || state.Messages[5].TextContent() != "There are 12 pencils." {
		t.Fatalf("settled snapshot = %+v, %v", state, err)
	}
}
